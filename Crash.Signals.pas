unit Crash.Signals;
// Crash-path unit: no range/overflow checks, whatever the host project enables.
{$R-}
{$Q-}

{ POSIX signal-based CPU snapshot for hardware exceptions (SIGSEGV/SIGFPE/SIGILL/SIGBUS).

  Part of the Crash Reporter library - standalone, EurekaLog-compatible
  crash/exception reporting for Delphi cross-platform targets.

  A Pascal `raise` goes through the language runtime, not through a signal -
  there are no CPU registers to grab for it, and we don't need them there
  (the call stack comes from Crash.CallStack). Hardware exceptions (access
  violation, divide by zero, illegal opcode) are delivered on POSIX through
  signals - by the kernel, with a ucontext that holds every register and the
  exact fault location. Those are what we snapshot.

  Chain logic:
    1. Install: sigaction(SIGSEGV/SIGFPE/SIGILL/SIGBUS) -> our handler, prev
       saved in GOldHandlers[SigNum].
    2. Signal caught -> the handler writes registers + 256 bytes of stack near
       RSP into the pre-allocated global GSignalSnapshot.
    3. Restore: sigaction(SigNum, @GOldHandlers[SigNum], nil) - put the Pascal
       RTL handler back.
    4. Return from the handler. RIP/PC is still on the faulting instruction,
       the CPU re-executes it, the kernel re-raises the signal - now it is
       handled by the Pascal RTL, which converts it into a Pascal exception
       that propagates up to the call-stack walker and then to the reporter,
       which builds the .el and pulls in the snapshot.

    Android stack-overflow exception: after a guard-page fault has committed its
    raw fallback, the handler calls _exit instead of returning to the exhausted
    stack. Bionic/Delphi RTL otherwise loops while trying to allocate the
    exception object on that same stack.

  Async-signal-safety:
    Inside the handler - only Move (memcpy is signal-safe), atomic operations,
    raw write/fsync, sigaction and Android _exit after a captured stack overflow.
    No allocations, no formatting, no logging.

  Scope:
    - Linux x86-64.
    - macOS x86-64 (Intel) + ARM64 (Apple Silicon).
    - Android ARM64 (aarch64 ucontext snapshot).
    - Everything else (32-bit ARM, iOS, Windows) - the API compiles to no-op
      stubs.

  Copyright (c) 2026 Vizit0r. BSD 2-Clause license (see LICENSE.txt). }

interface

uses
  Crash.RawFallback;

type
  { Alternate signal-stack verdict for one calling thread. Signal handlers are
    still process-global; only this stack is per-thread. }
  TCrashAltStackState = (
    casNotRequired, // signal capture is not compiled for this target
    casUnavailable, // query/allocation/registration failed
    casBorrowed,    // an active host/RTL stack already existed; never touch it
    casOwned        // Crash allocated and registered this thread's stack
  );

procedure CrashInstallSignalHandlers;
function CrashSignalHandlersInstalled: Boolean;
// True while every fault signal (SIGSEGV/SIGFPE/SIGILL/SIGBUS) is routed to
// the Crash handler. False when nothing is installed or off capture targets.
function CrashSignalHandlersArmed: Boolean;
// Hardware faults the handler (or the macOS Mach observer) has captured since
// start. Monotonic: a handled fault whose snapshot was retired still counts.
function CrashSignalFaultCount: Integer;
function CrashRegisterAltStackForCurrentThread: TCrashAltStackState;
procedure CrashUnregisterAltStackForCurrentThread;
function  CrashHasSignalSnapshot: Boolean;

// Exception lifecycle hooks, called by Crash.CallStack. The handler is one-shot
// and only a report re-arms it, so a hardware fault whose exception the
// application handles would leave the process without fault capture and leave
// its snapshot and committed raw record pending. Raised (on the raising thread,
// after its backtrace) re-arms the handler on the faulting thread and binds the
// pending snapshot to that exception. Released (when the exception object is
// freed; the caller holds the report gate) retires a snapshot no report has
// consumed: the fault was handled.
procedure CrashNoteExceptionRaised(AStackInfo: Pointer);
procedure CrashNoteExceptionReleased(AStackInfo: Pointer);
function  CrashExceptionOwnsPendingFault(AStackInfo: Pointer): Boolean;

// Drop a captured-but-unconsumed snapshot (host veto, discarded report) and
// reopen both slots, so it cannot shadow a later fault's Registers section.
procedure CrashDiscardPendingSnapshot;

// Returns the address of a PRIMARY hardware fault (RIP/PC) when one was captured
// AND it lies in the executable's own range (not a shared-lib / unwinder
// "secondary" fault). Lets the reporter re-insert the faulting frame -- which the
// signal "return + RTL re-raise" model drops from the libc backtrace -- back into
// the call stack. Read-only: does NOT consume the snapshot, so a later
// CrashTakeAndFormatSnapshots still emits the Registers section. Returns False for
// a soft Pascal `raise` (no signal -> no snapshot) and for syslib/secondary faults.
function  CrashPrimaryFaultAddr(out AAddr: UIntPtr): Boolean;

// The return address of the faulting frame's CALLER, read from the captured stack
// snapshot at [FP+8] (standard x86_64/ARM64 frame record: [FP]=saved FP,
// [FP+8]=saved return address). Lets the reporter splice the faulting frame into
// its REAL position -- right before the caller -- instead of at the very top.
// Bounded read from the 256-byte snapshot (never faults). False if that slot is
// outside the captured window (a large local frame) -> caller falls back to top.
function  CrashPrimaryFaultCallerAddr(out ACaller: UIntPtr): Boolean;

// Takes the snapshot from the global and formats BOTH blocks:
//   ARegistersSection  - EL-compatible "Registers:" + registers + Stack/Memory Dump.
//   ASignalInfoSection - our own metadata (Signal/Code/Fault addr/Invocations/Note)
//     as a separate "Crash Signal Info:" section - the EL Viewer does not parse
//     it, but the text is human-readable and does not interfere with parsing of
//     the Registers section.
// AExceptAddr = address of the exception this report is being built for
// (ExceptionLocation.CodeAddress); 0 = unknown, skips the address check. The
// snapshot is correlated with that exception BEFORE being attributed to it:
//   - captured on ANOTHER thread -> a CONCURRENT hardware fault: the EL Registers
//     section is suppressed (the Viewer must not present a foreign CPU context as
//     this exception's) and the registers/stack go into Crash Signal Info as an
//     explicitly-labeled foreign dump;
//   - same thread but RIP <> AExceptAddr (and not the secondary-unwinder
//     pattern) -> a STALE snapshot from an earlier handled fault: demoted the
//     same way.
// Both cases exist because the handler is one-shot (it uninstalls itself after
// the first catch until the reporter re-arms it), so a fault whose exception the
// app swallows leaves a pending snapshot that the NEXT report would otherwise
// inherit. Seen live (report CDFC1215): the header carried the main thread's
// CheckSynchronize AV while Registers/Stack dump held a worker thread's
// RemoveQueuedEvents #GP context.
// Resets the Captured/InvocationCount flags. If there was no snapshot, both ''.
procedure CrashTakeAndFormatSnapshots(AExceptAddr: UIntPtr;
  out ARegistersSection, ASignalInfoSection: String);

{ Calm-path formatter for a committed startup raw fallback record. Does not
  touch or consume the live signal slots. }
procedure CrashFormatRecoveredRaw(const ARaw: TCrashRawRecord;
  out ARegistersSection, ASignalInfoSection: String);

type
  { CPU registers captured by the macOS Mach handler (Crash.MacOS.MachExc) and
    handed to CrashRecordMacOSSnapshot. Mirrors x86_thread_state64 /
    arm_thread_state64. }
  TCrashMacOSRegs = record
    {$IF Defined(CPUARM64)}
    X:                  array[0..28] of UInt64;
    Fp, Lr, Sp, Pc:     UInt64;
    Cpsr:               UInt32;
    {$ELSE}
    Rax, Rbx, Rcx, Rdx, Rdi, Rsi, Rbp, Rsp: UInt64;
    R8, R9, R10, R11, R12, R13, R14, R15:    UInt64;
    Rip, Rflags, Cs:                         UInt64;
    {$ENDIF}
  end;

{ Record a snapshot captured by the macOS Mach exception handler into the same
  global the POSIX path uses, so CrashTakeAndFormatSnapshots emits the Registers
  section. No stack dump is taken (the watcher thread is not the faulting one).
  AFaultThreadID = pthread identity of the FAULTING thread (the watcher records
  on the faulting thread's behalf, so its own pthread_self would be wrong);
  0 = unknown, disables the thread-correlation check at report time.
  No-op when signal capture isn't compiled in. }
procedure CrashRecordMacOSSnapshot(const ARegs: TCrashMacOSRegs;
  ASignalNum, ASignalCode: Integer; AFaultAddr: UInt64;
  AStackBase: UInt64; AStackBytes: Pointer; AStackLen: Integer;
  AFaultThreadID: UInt64 = 0);

// RIP/PC of the interrupted context handed to a POSIX signal handler (the
// third sigaction argument). 0 when unavailable. Exposed for Crash.Freeze:
// its capture handler stamps the frozen thread's exact instruction with the
// same ucontext read the crash handler uses. Async-signal-safe.
function CrashContextInstructionPointer(AContext: Pointer): UInt64;

implementation

{$IF (Defined(LINUX) and Defined(CPUX64)) or
     (Defined(ANDROID) and Defined(CPUARM64)) or
     (Defined(MACOS) and (Defined(CPUX64) or Defined(CPUARM64)))}
  {$DEFINE CRASH_SIGCAP}
{$ENDIF}

// Delphi does NOT define LINUX on Android, but bionic shares Linux's sigaction /
// siginfo / ucontext field names, so the POSIX field-access code below selects on
// this combined symbol (macOS keeps its own branches).
{$IF Defined(LINUX) or Defined(ANDROID)}
  {$DEFINE CRASH_LINUXLIKE}
{$ENDIF}

{$IF Defined(CRASH_SIGCAP)}

uses
  System.SysUtils,
  System.SyncObjs,
  Posix.Signal,
  Posix.Pthread,
  Posix.String_,
  Posix.Unistd,
  Crash.ThreadCapture;

const
  STACK_DUMP_BYTES = CRASH_RAW_STACK_BYTES;
  CRLF             = #13#10;

type
  TSignalSnapshot = TCrashRawPrimarySnapshot;
  TConcurrentSignal = TCrashRawConcurrentSnapshot;

var
  GSignalSnapshot: TSignalSnapshot;
  GConcurrentSignal: TConcurrentSignal;
  GZeroStackBytes: array[0..STACK_DUMP_BYTES - 1] of Byte;
  GSnapshotEpoch:  Integer = 0;  // bumped by TakeSnapshot; pairs a concurrent claim with its primary capture cycle
  GOldHandlers:    array[1..31] of sigaction_t;
  GInstalled:      Boolean = False;
  GHandlerSpent:   Integer = 0;   // 1 = the handler restored prev and awaits re-arm
  GFaultCount:     Integer = 0;   // monotonic count of captured hardware faults
  GOwnerInfo:      Pointer = nil; // stack info of the exception bound to the pending snapshot
  GOwnerEpoch:     Integer = -1;  // GSnapshotEpoch of that binding
  GSuccessorInfo:  Pointer = nil; // latest later exception on the owner's thread (a wrapper)

threadvar
  GAltStackRegistered: Boolean;
  GAltStackState: TCrashAltStackState;
  GOwnedAltStack: Pointer;

const
  // 64 KB: comfortably above every platform's MINSIGSTKSZ (macOS demands 32 KB;
  // Linux with AVX-512 xsave frames can require ~12 KB).
  ALT_STACK_BYTES = 64 * 1024;
  // SS_DISABLE is absent from Delphi's Linux Posix.Signal, and its value
  // differs per platform (Linux=2, macOS=4).
  ALT_SS_DISABLE  = {$IF Defined(CRASH_LINUXLIKE)}2{$ELSEIF Defined(MACOS)}4{$ENDIF};

function CrashRegisterAltStackForCurrentThread: TCrashAltStackState;
// Register an alternate signal stack for the CALLING thread. Without it
// SA_ONSTACK is inert and a stack-overflow SIGSEGV can kill the process before
// the handler starts. Idempotent per thread: an owned/borrowed verdict is reused
// without allocating again.
var
  SS, OldSS: stack_t;
  NewStack: Pointer;
begin
  if GAltStackRegistered then
    Exit(GAltStackState);
  GAltStackRegistered := True;
  GAltStackState := casUnavailable;
  GOwnedAltStack := nil;

  // Respect a pre-registered alt-stack (host or RTL): it is per-thread state
  // owned by whoever set it.
  FillChar(OldSS, SizeOf(OldSS), 0);
  if sigaltstack(nil, @OldSS) <> 0 then
    Exit(GAltStackState);
  if (OldSS.ss_sp <> nil) and
     ((OldSS.ss_flags and ALT_SS_DISABLE) = 0) then
  begin
    GAltStackState := casBorrowed;
    Exit(GAltStackState);
  end;

  try
    GetMem(NewStack, ALT_STACK_BYTES);
  except
    Exit(GAltStackState);
  end;
  FillChar(SS, SizeOf(SS), 0);
  SS.ss_sp    := NewStack;
  SS.ss_size  := ALT_STACK_BYTES;
  SS.ss_flags := 0;
  if sigaltstack(@SS, nil) <> 0 then
  begin
    FreeMem(NewStack);
    Exit(GAltStackState);
  end;
  GOwnedAltStack := NewStack;
  GAltStackState := casOwned;
  Result := GAltStackState;
end;

procedure CrashUnregisterAltStackForCurrentThread;
// Intended for the final finally-block of the calling thread. A borrowed stack
// is never modified. An owned buffer is freed only after it is no longer the
// active kernel stack; uncertainty deliberately leaks instead of risking UAF.
var
  CurrentSS, DisableSS: stack_t;
  Owned: Pointer;
begin
  if not GAltStackRegistered then
    Exit;
  if GAltStackState <> casOwned then
  begin
    GAltStackRegistered := False;
    GAltStackState := casNotRequired;
    Exit;
  end;

  Owned := GOwnedAltStack;
  if Owned = nil then
    Exit;
  FillChar(CurrentSS, SizeOf(CurrentSS), 0);
  if sigaltstack(nil, @CurrentSS) <> 0 then
    Exit;

  if (CurrentSS.ss_sp = Owned) and
     ((CurrentSS.ss_flags and ALT_SS_DISABLE) = 0) then
  begin
    FillChar(DisableSS, SizeOf(DisableSS), 0);
    // Keep sp/size valid for SS_DISABLE: XNU checks the size.
    DisableSS.ss_sp := Owned;
    DisableSS.ss_size := ALT_STACK_BYTES;
    DisableSS.ss_flags := ALT_SS_DISABLE;
    if sigaltstack(@DisableSS, nil) <> 0 then
      Exit;
  end;
  // Either SS_DISABLE succeeded, the stack was already disabled, or the host
  // replaced it with another active stack. In every case Owned is no longer
  // registered; never touch the current foreign pointer.
  FreeMem(Owned);
  GOwnedAltStack := nil;
  GAltStackRegistered := False;
  GAltStackState := casNotRequired;
end;

function ExtractFaultAddr(SigInfo: Psiginfo_t): UInt64; inline;
begin
  Result := 0;
  if SigInfo = nil then Exit;
  {$IF Defined(CRASH_LINUXLIKE)}
  Result := UInt64(NativeUInt(SigInfo._sifields._sigfault.si_addr));
  {$ELSEIF Defined(MACOS)}
  Result := UInt64(NativeUInt(SigInfo.si_addr));
  {$ENDIF}
end;

function CurrentThreadIdent: UInt64; inline;
// pthread_self is a thread-register/TLS read on glibc/bionic/macOS - async-
// signal-safe in practice (no locks, no allocation). Used purely as an identity
// value for snapshot<->exception correlation, never dereferenced. pthread_t is
// an opaque integer/pointer whose declared Delphi type differs per platform -
// the NativeUInt cast normalizes it; both sides of the comparison (handler and
// report) go through this same function, so the width always matches.
begin
  Result := CrashCurrentPThreadIdent;
end;

function ExtractIPFromContext(Ctx: Pointer): UInt64;
// RIP/PC-only ucontext read for the concurrent-fault slot (the primary slot uses
// the full CaptureFromUContext). Async-signal-safe: dereference + assignment.
begin
  Result := 0;
  if Ctx = nil then Exit;
  {$IF Defined(LINUX) and Defined(CPUX64)}
  Result := UInt64(Pucontext_t(Ctx).uc_mcontext.gregs[REG_RIP]);
  {$ELSEIF Defined(MACOS) and Defined(CPUX64)}
  if Pucontext_t(Ctx).uc_mcontext <> nil then
    Result := Pucontext_t(Ctx).uc_mcontext^.__ss.__rip;
  {$ELSEIF Defined(MACOS) and Defined(CPUARM64)}
  if Pucontext_t(Ctx).uc_mcontext <> nil then
    Result := Pucontext_t(Ctx).uc_mcontext^.__ss.__pc;
  {$ELSEIF Defined(ANDROID) and Defined(CPUARM64)}
  Result := UInt64(Pucontext_t(Ctx).uc_mcontext.arm_pc);
  {$ENDIF}
end;

function CrashContextInstructionPointer(AContext: Pointer): UInt64;
begin
  Result := CrashThreadCaptureContextInstructionPointer(AContext);
end;

procedure CaptureFromUContext(Ctx: Pointer);
// Async-signal-safe: primitive assignments + dereference.
{$IF Defined(LINUX) and Defined(CPUX64)}
var
  UC: Pucontext_t;
begin
  if Ctx = nil then Exit;
  UC := Pucontext_t(Ctx);
  GSignalSnapshot.Kind := Ord(skLinuxX64);
  with GSignalSnapshot, UC.uc_mcontext do
  begin
    R8  := UInt64(gregs[REG_R8]);   R9  := UInt64(gregs[REG_R9]);
    R10 := UInt64(gregs[REG_R10]);  R11 := UInt64(gregs[REG_R11]);
    R12 := UInt64(gregs[REG_R12]);  R13 := UInt64(gregs[REG_R13]);
    R14 := UInt64(gregs[REG_R14]);  R15 := UInt64(gregs[REG_R15]);
    Rdi := UInt64(gregs[REG_RDI]);  Rsi := UInt64(gregs[REG_RSI]);
    Rbp := UInt64(gregs[REG_RBP]);  Rbx := UInt64(gregs[REG_RBX]);
    Rdx := UInt64(gregs[REG_RDX]);  Rax := UInt64(gregs[REG_RAX]);
    Rcx := UInt64(gregs[REG_RCX]);  Rsp := UInt64(gregs[REG_RSP]);
    Rip := UInt64(gregs[REG_RIP]);  Rflags := UInt64(gregs[REG_EFL]);
    Cs  := UInt64(gregs[REG_CSGSFS]) and $FFFF;
  end;
end;
{$ELSEIF Defined(MACOS) and Defined(CPUX64)}
var
  UC: Pucontext_t;
begin
  if Ctx = nil then Exit;
  UC := Pucontext_t(Ctx);
  if UC.uc_mcontext = nil then Exit;
  GSignalSnapshot.Kind := Ord(skMacOSX64);
  with GSignalSnapshot, UC.uc_mcontext^.__ss do
  begin
    Rax := __rax; Rbx := __rbx; Rcx := __rcx; Rdx := __rdx;
    Rdi := __rdi; Rsi := __rsi; Rbp := __rbp; Rsp := __rsp;
    R8  := __r8;  R9  := __r9;  R10 := __r10; R11 := __r11;
    R12 := __r12; R13 := __r13; R14 := __r14; R15 := __r15;
    Rip := __rip; Rflags := __rflags; Cs := __cs;
  end;
end;
{$ELSEIF Defined(MACOS) and Defined(CPUARM64)}
var
  UC: Pucontext_t;
  I:  Integer;
begin
  if Ctx = nil then Exit;
  UC := Pucontext_t(Ctx);
  if UC.uc_mcontext = nil then Exit;
  GSignalSnapshot.Kind := Ord(skMacOSArm64);
  with GSignalSnapshot, UC.uc_mcontext^.__ss do
  begin
    for I := 0 to 28 do X[I] := __x[I];
    Fp := __fp; Lr := __lr; Sp := __sp; Pc := __pc; Cpsr := __cpsr;
  end;
end;
{$ELSEIF Defined(ANDROID) and Defined(CPUARM64)}
var
  UC: Pucontext_t;
  I:  Integer;
begin
  if Ctx = nil then Exit;
  UC := Pucontext_t(Ctx);
  // Android (bionic) aarch64 sigcontext: regs[0..30] = x0..x30, then arm_sp /
  // arm_pc / pstate. uc_mcontext is by value (not a pointer) here. Layout from the
  // RTL android SignalTypes.inc (sigcontext_t / ucontext_t).
  GSignalSnapshot.Kind := Ord(skLinuxArm64);
  for I := 0 to 28 do
    GSignalSnapshot.X[I] := UC.uc_mcontext.regs[I];
  GSignalSnapshot.Fp   := UC.uc_mcontext.regs[29];
  GSignalSnapshot.Lr   := UC.uc_mcontext.regs[30];
  GSignalSnapshot.Sp   := UC.uc_mcontext.arm_sp;
  GSignalSnapshot.Pc   := UC.uc_mcontext.arm_pc;
  GSignalSnapshot.Cpsr := UInt32(UC.uc_mcontext.pstate);
end;
{$ENDIF}

function GetStackPointer: UInt64; inline;
begin
  {$IF Defined(CPUX64)}
  Result := GSignalSnapshot.Rsp;
  {$ELSEIF Defined(CPUARM64)}
  Result := GSignalSnapshot.Sp;
  {$ELSE}
  Result := 0;
  {$ENDIF}
end;

procedure CopyStackTop(SP: UInt64);
// Async-signal-safe: Move (memcpy) over raw memory. If SP is invalid we get a
// nested SIGSEGV; SIGSEGV is blocked inside the handler by default, so the
// kernel terminates the process immediately. That loses the snapshot, but it
// cannot be guarded against without setjmp/mprotect - a rare stack-overflow case.
begin
  if SP = 0 then Exit;
  GSignalSnapshot.StackBaseAddr := SP;
  Move(Pointer(NativeUInt(SP))^,
       GSignalSnapshot.StackBytes[0],
       STACK_DUMP_BYTES);
end;

function CrashLooksLikeStackOverflow(const SP, FaultAddr: UInt64): Boolean;
// A stack-growth guard fault is normally at/below the interrupted SP. Avoid the
// bounded stack copy in that narrow window: crossing the guard would recurse
// into SIGSEGV before the raw fallback can publish anything.
const
  STACK_GUARD_WINDOW = 64 * 1024;
begin
  Result := (SP <> 0) and (FaultAddr <> 0) and
    (((FaultAddr <= SP) and (SP - FaultAddr <= STACK_GUARD_WINDOW)) or
     ((FaultAddr > SP) and (FaultAddr - SP <= 4096)));
end;

procedure CrashSignalHandler(SigNum: Integer; SigInfo: Psiginfo_t;
  Context: Pointer); cdecl;
var
  Restored: sigaction_t;
  ClaimEpoch: Integer;
  SP: UInt64;
  IsStackOverflow: Boolean;
begin
  TInterlocked.Increment(GFaultCount);
  TInterlocked.Increment(GSignalSnapshot.InvocationCount);
  // Read the capture-cycle epoch on ENTRY, before any claim attempt: read
  // after the CAS it could already belong to the NEXT cycle (TakeSnapshot in
  // between), and a stale slot would pass that cycle's epoch gate.
  ClaimEpoch := GSnapshotEpoch;

  if TInterlocked.CompareExchange(GSignalSnapshot.Claimed, 1, 0) = 0 then
  begin
    GSignalSnapshot.SignalNum := SigNum;
    GSignalSnapshot.SignalCode := 0;
    GSignalSnapshot.FaultAddr := 0;
    GSignalSnapshot.ThreadID  := CurrentThreadIdent;
    GSignalSnapshot.StackBaseAddr := 0;
    Move(GZeroStackBytes[0], GSignalSnapshot.StackBytes[0],
      STACK_DUMP_BYTES);
    if SigInfo <> nil then
    begin
      GSignalSnapshot.SignalCode := SigInfo.si_code;
      GSignalSnapshot.FaultAddr  := ExtractFaultAddr(SigInfo);
    end;
    CaptureFromUContext(Context);
    SP := GetStackPointer;
    IsStackOverflow := CrashLooksLikeStackOverflow(SP,
      GSignalSnapshot.FaultAddr);
    if not IsStackOverflow then
      CopyStackTop(SP);
    // Publish AFTER the fields are complete - a reader keying on Captured=1
    // must never see a half-filled snapshot.
    TInterlocked.Exchange(GSignalSnapshot.Captured, 1);
    CrashRawBeginSlot(CRASH_RAW_SLOT_PRIMARY);
    CrashRawCommitPrimary(GSignalSnapshot);
    {$IF Defined(ANDROID)}
    { Bionic's signal chain hands a guard-page fault to the Delphi RTL after we
      return. The RTL then tries to allocate an exception on the exhausted
      stack, faults again and can loop forever at full CPU. The durable raw
      fallback is already published; terminate without finalization instead of
      returning to an unusable stack. _exit is async-signal-safe. }
    if IsStackOverflow then
      Posix.Unistd._exit(128 + SigNum);
    {$ENDIF}
  end
  else if TInterlocked.CompareExchange(GConcurrentSignal.Claimed, 1, 0) = 0 then
  begin
    // The primary slot is already pending: a SECOND hardware fault arrived
    // before the report consumed the first snapshot (report not written yet, or
    // that fault's exception got swallowed by the app). Keep its location so
    // the report can NAME the concurrent fault instead of losing it; a full
    // second register set is not worth the extra handler complexity.
    GConcurrentSignal.Epoch := ClaimEpoch;
    GConcurrentSignal.SignalNum := SigNum;
    GConcurrentSignal.SignalCode := 0;
    GConcurrentSignal.FaultAddr := 0;
    if SigInfo <> nil then
    begin
      GConcurrentSignal.SignalCode := SigInfo.si_code;
      GConcurrentSignal.FaultAddr  := ExtractFaultAddr(SigInfo);
    end;
    GConcurrentSignal.IP       := ExtractIPFromContext(Context);
    GConcurrentSignal.ThreadID := CurrentThreadIdent;
    TInterlocked.Exchange(GConcurrentSignal.Captured, 1);
    CrashRawBeginSlot(CRASH_RAW_SLOT_CONCURRENT);
    CrashRawCommitConcurrent(GConcurrentSignal);
  end;

  if (SigNum >= Low(GOldHandlers)) and (SigNum <= High(GOldHandlers)) then
  begin
    TInterlocked.Exchange(GHandlerSpent, 1);
    Restored := GOldHandlers[SigNum];
    sigaction(SigNum, @Restored, nil);
  end;
end;

procedure SetHandlerInAction(var Act: sigaction_t; H: TSigActionHandler); inline;
// The union field has different names on Linux vs macOS - isolate the difference.
begin
  {$IF Defined(CRASH_LINUXLIKE)}
  Act._u.sa_sigaction := H;
  {$ELSEIF Defined(MACOS)}
  Act.__sigaction_handler.sa_sigaction := H;
  {$ENDIF}
end;

function PrevIsOurselves(const Prev: sigaction_t): Boolean; inline;
// If the prev handler is already ours (re-install scenario), don't lose the
// original Pascal RTL handler - keep whatever is in GOldHandlers right now.
// IMPORTANT: @Prev._u.sa_sigaction for a procedural field in Delphi yields the
// VALUE of the field (the handler function address), without an extra ^. The
// extra ^ would read machine code at the handler address instead of the address
// itself - then the comparison is always False, the second (ForceQueue) install
// would save OUR handler into GOldHandlers, and restore-prev would loop back
// onto ourselves (self-pingpong -> hang).
var
  Self, Stored: NativeUInt;
begin
  Self := NativeUInt(@CrashSignalHandler);
  {$IF Defined(CRASH_LINUXLIKE)}
  Stored := NativeUInt(@Prev._u.sa_sigaction);
  {$ELSEIF Defined(MACOS)}
  Stored := NativeUInt(@Prev.__sigaction_handler.sa_sigaction);
  {$ELSE}
  Stored := 0;
  {$ENDIF}
  Result := Stored = Self;
end;

procedure InstallOne(SigNum: Integer);
var
  Act, Prev: sigaction_t;
  CaptureSignal: Integer;
begin
  if (SigNum < Low(GOldHandlers)) or (SigNum > High(GOldHandlers)) then Exit;
  FillChar(Act, SizeOf(Act), 0);
  FillChar(Prev, SizeOf(Prev), 0);
  SetHandlerInAction(Act, CrashSignalHandler);
  // SA_ONSTACK pairs with the alternate stack registered in InstallAltStackOnce
  // - without one the handler could not even start on a stack-overflow fault.
  Act.sa_flags := SA_SIGINFO or SA_ONSTACK;
  sigemptyset(Act.sa_mask);
  // A late Crash.ThreadCapture acquire (for example EnableFreezeDetection
  // after reporter Init) refreshes all fault actions through the centralized
  // callback below. Never maintain per-signal masks at the call sites.
  CaptureSignal := CrashThreadCaptureSignalNumber;
  if (CaptureSignal > 0) and (CaptureSignal <> SigNum) then
    CrashSigSetAdd(Act.sa_mask, CaptureSignal);
  sigaction(SigNum, @Act, @Prev);
  // Save prev only if it is NOT ourselves (guard against the re-install chain)
  // AND if nothing has been saved yet. The FIRST install catches the Pascal RTL
  // handler (before FMXLinux replaces SIGSEGV with its own stub at FmuxInit).
  // The SECOND (ForceQueue) install already sees the FMXLinux stub as prev - if
  // we saved it, restore-prev would re-fault onto the stub -> pingpong/hang.
  // So we keep the first (Pascal RTL) prev and never overwrite it.
  if not PrevIsOurselves(Prev) then
    {$IF Defined(CRASH_LINUXLIKE)}
    if NativeUInt(@GOldHandlers[SigNum]._u.sa_sigaction) = 0 then
      GOldHandlers[SigNum] := Prev;
    {$ELSE}
    GOldHandlers[SigNum] := Prev;
    {$ENDIF}
end;

procedure ReinstallFaultActions;
// Clear the spent mark BEFORE installing: a fault landing in between marks the
// handler spent again and at worst costs one redundant re-arm later.
begin
  TInterlocked.Exchange(GHandlerSpent, 0);
  InstallOne(SIGSEGV);
  InstallOne(SIGFPE);
  InstallOne(SIGILL);
  InstallOne(SIGBUS);
end;

procedure CrashInstallSignalHandlers;
// Idempotent (re-entry allowed). Called twice at startup (immediately + via
// TThread.ForceQueue once the platform is initialised), after every report and,
// through CrashNoteExceptionRaised, after every hardware fault whose exception
// the application handles: at the end our handler restores prev and thereby
// removes itself from active, so without a re-install the next hardware crash
// would bypass us (no snapshot). InstallOne keeps the FIRST (Pascal RTL) prev
// and never overwrites it with later (FMXLinux stub) ones - see there.
begin
  if not GInstalled then
  begin
    FillChar(GSignalSnapshot, SizeOf(GSignalSnapshot), 0);
    FillChar(GConcurrentSignal, SizeOf(GConcurrentSignal), 0);
  end;
  GInstalled := True;
  CrashRegisterAltStackForCurrentThread;
  ReinstallFaultActions;
end;

function CrashSignalHandlersInstalled: Boolean;
begin
  Result := GInstalled;
end;

function CrashSignalHandlersArmed: Boolean;
const
  FaultSignals: array[0..3] of Integer = (SIGSEGV, SIGFPE, SIGILL, SIGBUS);
var
  Current: sigaction_t;
  SigNum: Integer;
begin
  Result := GInstalled;
  if not Result then
    Exit;
  for SigNum in FaultSignals do
  begin
    FillChar(Current, SizeOf(Current), 0);
    if (sigaction(SigNum, nil, @Current) <> 0) or
       (not PrevIsOurselves(Current)) then
      Exit(False);
  end;
end;

function CrashHasSignalSnapshot: Boolean;
begin
  Result := GSignalSnapshot.Captured = 1;
end;

function CrashSignalFaultCount: Integer;
begin
  Result := TInterlocked.CompareExchange(GFaultCount, 0, 0);
end;

function SignalNameOf(SigNum: Integer): String;
begin
  case SigNum of
    SIGSEGV: Result := 'SIGSEGV';
    SIGFPE:  Result := 'SIGFPE';
    SIGILL:  Result := 'SIGILL';
    SIGBUS:  Result := 'SIGBUS';
    SIGABRT: Result := 'SIGABRT';
  else
    Result := 'signal ' + IntToStr(SigNum);
  end;
end;

function Hex16(V: UInt64): String; inline;
begin
  Result := Format('%.16x', [V]);
end;

function GuessSnapshotIsSecondary(RIP, AFaultAddr: UInt64): Boolean; inline;
// Heuristic: on Linux/macOS x86-64 the exe is mapped into the lower half of the
// address space (<= ~4 GiB here), shared libs/mmap into the upper half
// (>= ~0x7000_0000_0000). A snapshotted RIP in the shared-lib range USUALLY means
// our handler fired not on the primary faulting instruction in our code but
// already inside the Pascal RTL stack unwinder / call-stack reader. In that
// case the primary crash went straight to the Pascal RTL SignalConverter, which
// overwrote our sigaction before the fault.
//
// EXCEPTION - an instruction-fetch fault (FaultAddr = RIP): the CPU faulted
// FETCHING the instruction at RIP, i.e. control flow jumped to a wild address
// (call/jmp through a dangling function pointer, a smashed return address, a
// corrupt vtable). That IS the primary crash even when the target lands in the
// shared-lib range, so it must NOT be suppressed. The unwinder, in contrast,
// faults on a DATA read (RIP = valid libc code, FaultAddr <> RIP). Keeping a
// fetch fault primary preserves its Registers + Stack dump - which hold the bad
// pointer and the caller return addresses needed to locate the call site.
begin
  if (AFaultAddr <> 0) and (AFaultAddr = RIP) then
    Exit(False);
  {$IF Defined(ANDROID)}
  // The x64 "low exe vs high shared-lib" split does NOT hold on Android: our own
  // code lives in the app's own .so, mmap'd high alongside the system libs, so the
  // address-range test would misclassify real faults in our code as secondary and
  // suppress the Registers section. Treat every captured fault as primary here
  // (a module-range check via dladdr could refine this later).
  Result := False;
  {$ELSE}
  Result := RIP >= UInt64($700000000000);
  {$ENDIF}
end;

function CrashPrimaryFaultAddr(out AAddr: UIntPtr): Boolean;
// Read-only probe of the captured snapshot (no consume/reset). True only for a
// primary hardware fault in our exe range -- the case where the libc backtrace
// dropped the faulting frame and the reporter should re-insert it.
var
  RIP: UInt64;
begin
  AAddr := 0;
  Result := False;
  if GSignalSnapshot.Captured <> 1 then Exit;     // no signal -> soft raise / nothing
  {$IF Defined(CPUX64)}
  RIP := GSignalSnapshot.Rip;
  {$ELSEIF Defined(CPUARM64)}
  RIP := GSignalSnapshot.Pc;
  {$ELSE}
  RIP := 0;
  {$ENDIF}
  if (RIP = 0) or GuessSnapshotIsSecondary(RIP, GSignalSnapshot.FaultAddr) then Exit;  // syslib / unwinder fault
  AAddr := UIntPtr(RIP);
  Result := True;
end;

function CrashPrimaryFaultCallerAddr(out ACaller: UIntPtr): Boolean;
// [FP+8] = caller return address. The snapshot copied StackBytes starting at SP
// (StackBaseAddr=SP), so [FP+8] sits at byte offset (FP - SP) + 8 within it.
var
  FP, SP: UInt64;
  Offset: Integer;
begin
  ACaller := 0;
  Result := False;
  if GSignalSnapshot.Captured <> 1 then Exit;
  {$IF Defined(CPUX64)}
  FP := GSignalSnapshot.Rbp;  SP := GSignalSnapshot.Rsp;
  {$ELSEIF Defined(CPUARM64)}
  FP := GSignalSnapshot.Fp;   SP := GSignalSnapshot.Sp;
  {$ELSE}
  FP := 0;  SP := 0;
  {$ENDIF}
  if (FP = 0) or (SP = 0) or (FP < SP) then Exit;
  if (FP - SP) > STACK_DUMP_BYTES then Exit; // also keeps the Integer cast below truncation-safe
  Offset := Integer(FP - SP) + SizeOf(Pointer);
  if (Offset < 0) or (Offset + SizeOf(UInt64) > STACK_DUMP_BYTES) then Exit;
  ACaller := UIntPtr(PUInt64(@GSignalSnapshot.StackBytes[Offset])^);
  Result := ACaller <> 0;
end;

{$IF Defined(CPUX64) or Defined(CPUARM64)}
function ReadStackQword(const S: TSignalSnapshot; ByteOffset: Integer): UInt64; inline;
// Read an 8-byte qword at the given offset in our StackBytes (for column 1 of the dump).
var
  P: PUInt64;
begin
  if (ByteOffset < 0) or (ByteOffset + 8 > Length(S.StackBytes)) then
    Exit(0);
  P := @S.StackBytes[ByteOffset];
  Result := P^;
end;

function ReadStackByte(const S: TSignalSnapshot; ByteOffset: Integer): Byte; inline;
begin
  if (ByteOffset < 0) or (ByteOffset >= Length(S.StackBytes)) then
    Exit(0);
  Result := S.StackBytes[ByteOffset];
end;

function FormatStackDumpRow(const S: TSignalSnapshot; RowIdx: Integer): String;
// One row of the EL CPU dump:
//   '<stack_addr>: <stack_val>   <mem_addr>: XX XX...XX  ASCII'
// Stack column - 16 qwords in reverse order (from stack depth to top).
// Memory column - 16 rows x 16 bytes. We have no dump near RIP, so for the
// memory column we reuse the same stack bytes (16 bytes per row, strictly
// contiguous). An analyst sees the real RIP/RAX separately in the registers and
// won't be confused.
const
  StackDepth = 16;
var
  StackOff:   Integer;
  StackAddr, StackVal, MemAddr: UInt64;
  HexPart, AsciiPart:           String;
  J:                            Integer;
  B:                            Byte;
begin
  // EL: the stack is drawn in reverse, i.e. row0 = deepest (RSP + 15*8),
  // row15 = top of stack (RSP).
  StackOff  := (StackDepth - 1 - RowIdx) * SizeOf(UInt64);
  StackAddr := S.StackBaseAddr + UInt64(StackOff);
  StackVal  := ReadStackQword(S, StackOff);

  // Memory column - 16 rows of 16 contiguous bytes from base.
  MemAddr := S.StackBaseAddr + UInt64(RowIdx * 16);

  HexPart   := '';
  AsciiPart := '';
  for J := 0 to 15 do
  begin
    B := ReadStackByte(S, RowIdx * 16 + J);
    HexPart := HexPart + Format('%.2x ', [B]);
    if (B >= 32) and (B <= 126) then
      AsciiPart := AsciiPart + Char(B)
    else
      AsciiPart := AsciiPart + '.';
  end;

  Result := Format('%s: %s   %s: %s %s',
    [Hex16(StackAddr), Hex16(StackVal), Hex16(MemAddr), HexPart, AsciiPart]);
end;
{$ENDIF}

function TakeSnapshot(out S: TSignalSnapshot; out C: TConcurrentSignal): Boolean;
// Atomically grab + reset the global snapshot, together with the concurrent-
// fault slot that rides along with it. Returns False if nothing was captured.
begin
  FillChar(C, SizeOf(C), 0);
  Result := GSignalSnapshot.Captured = 1;
  if not Result then Exit;
  S := GSignalSnapshot;
  // Reset the concurrent slot only when its writer has PUBLISHED: unclaiming a
  // half-filled slot would let a second writer in mid-fill.
  if GConcurrentSignal.Captured = 1 then
  begin
    // Accept only a slot claimed during THIS capture cycle: a slot published
    // late (after its cycle was consumed) must not pose as the companion of
    // the next, unrelated fault.
    if GConcurrentSignal.Epoch = GSnapshotEpoch then
      C := GConcurrentSignal;
    TInterlocked.Exchange(GConcurrentSignal.Captured, 0);
    TInterlocked.Exchange(GConcurrentSignal.Claimed, 0);
  end;
  TInterlocked.Exchange(GSignalSnapshot.Captured, 0);
  TInterlocked.Exchange(GSignalSnapshot.InvocationCount, 0);
  // Reopen the slot only after the copy above is done, and advance the epoch
  // strictly AFTER the reopen: a writer entering between the two steps stamps
  // the OLD epoch and is conservatively dropped by the next take. Advancing
  // the epoch first would let a writer stamp the NEW cycle while the primary
  // slot is still closed - its late-published concurrent slot could then pose
  // as the NEXT, unrelated fault's companion.
  TInterlocked.Exchange(GSignalSnapshot.Claimed, 0);
  TInterlocked.Increment(GSnapshotEpoch);
end;

procedure CrashDiscardPendingSnapshot;
var
  S: TSignalSnapshot;
  C: TConcurrentSignal;
begin
  TakeSnapshot(S, C);
end;

procedure CrashNoteExceptionRaised(AStackInfo: Pointer);
// The RTL has already taken the re-fault and is raising its exception, so
// re-installing cannot bounce this fault back into our handler. Only the
// faulting thread re-arms: another thread may still be between our handler and
// its own re-fault. An unrecorded fault (both slots busy elsewhere) re-arms
// from any thread; a racing re-fault then only re-enters the handler once.
var
  SelfID: UInt64;
  Epoch: Integer;
begin
  if not GInstalled then
    Exit;
  SelfID := CurrentThreadIdent;
  if TInterlocked.CompareExchange(GHandlerSpent, 0, 0) <> 0 then
    if ((GSignalSnapshot.Captured = 1) and (GSignalSnapshot.ThreadID = SelfID)) or
       ((GConcurrentSignal.Captured = 1) and
        (GConcurrentSignal.ThreadID = SelfID)) or
       ((GSignalSnapshot.Captured <> 1) and
        (GConcurrentSignal.Captured <> 1)) then
      ReinstallFaultActions;

  // Bind the first exception raised on the faulting thread of this capture
  // cycle: that is the fault's own Pascal exception. A later one on the same
  // thread is remembered as its successor (typically a wrapper raised from the
  // fault's except block).
  if (AStackInfo = nil) or (GSignalSnapshot.Captured <> 1) or
     (GSignalSnapshot.ThreadID <> SelfID) then
    Exit;
  Epoch := GSnapshotEpoch;
  if TInterlocked.CompareExchange(GOwnerEpoch, 0, 0) <> Epoch then
  begin
    TInterlocked.Exchange(GSuccessorInfo, nil);
    TInterlocked.Exchange(GOwnerEpoch, Epoch);
    TInterlocked.Exchange(GOwnerInfo, AStackInfo);
  end
  else if TInterlocked.CompareExchange(GOwnerInfo, nil, nil) <> nil then
    TInterlocked.Exchange(GSuccessorInfo, AStackInfo);
end;

function CrashExceptionOwnsPendingFault(AStackInfo: Pointer): Boolean;
begin
  Result := (AStackInfo <> nil) and
    ((TInterlocked.CompareExchange(GOwnerInfo, nil, nil) = AStackInfo) or
     (TInterlocked.CompareExchange(GSuccessorInfo, nil, nil) = AStackInfo));
end;

procedure CrashNoteExceptionReleased(AStackInfo: Pointer);
// A report always consumes the snapshot before the exception object is freed
// (ExceptProc/ExceptionAcquired/OnException run while it is alive), which
// advances the epoch. A snapshot still pending in its own cycle therefore
// belongs to a fault the application handled: drop it and retire its raw
// generation, so neither a later report nor the next startup presents it.
// While a successor is alive the fault is still in flight under another
// exception (re-raised as a wrapper): the binding moves to it instead.
var
  Successor: Pointer;
begin
  if AStackInfo = nil then
    Exit;
  if TInterlocked.CompareExchange(GOwnerInfo, nil, AStackInfo) <> AStackInfo then
  begin
    // A successor freed before its owner was handled inside the fault's
    // except block; the owner keeps the binding.
    TInterlocked.CompareExchange(GSuccessorInfo, nil, AStackInfo);
    Exit;
  end;
  Successor := TInterlocked.Exchange(GSuccessorInfo, nil);
  if (Successor <> nil) and (GSignalSnapshot.Captured = 1) and
     (GSnapshotEpoch = TInterlocked.CompareExchange(GOwnerEpoch, 0, 0)) then
  begin
    TInterlocked.Exchange(GOwnerInfo, Successor);
    Exit;
  end;
  if (GSignalSnapshot.Captured = 1) and
     (GSnapshotEpoch = TInterlocked.CompareExchange(GOwnerEpoch, 0, 0)) then
  begin
    CrashDiscardPendingSnapshot;
    CrashRawRotate(True);
  end;
  if TInterlocked.CompareExchange(GHandlerSpent, 0, 0) <> 0 then
    ReinstallFaultActions;
end;

function FormatRegistersSection(const S: TSignalSnapshot): String;
// EL-compatible "Registers:" section text. No extra labels - otherwise the EL
// Viewer fails to parse the Stack/Memory Dump.
var
  SB:   TStringBuilder;
  Kind: TCrashRawSnapshotKind;
  {$IF Defined(CPUX64)}
  RIP, RSP_, EXP_, STK_: UInt64;
  {$ENDIF}
  I:    Integer;
begin
  Kind := TCrashRawSnapshotKind(S.Kind);

  {$IF Defined(CPUX64)}
  RIP  := S.Rip;
  RSP_ := S.Rsp;
  EXP_ := RIP;   // ExceptionAddress - same RIP in our snapshot
  STK_ := RSP_;  // StackPoint - same RSP
  {$ENDIF}

  SB := TStringBuilder.Create;
  try
    // ===== Section header (EL format) =====
    // IMPORTANT: the EL .el file uses "Registers:" and NOT "CPU:" - "CPU" is
    // only the dialog tab caption (mtDialog_CPUCaption.Val); the section header
    // in the .el is mtCPU_Registers.Val = 'Registers'. The EurekaLog Viewer
    // looks strictly for "Registers:" - "CPU:" shows empty.
    SB.Append('Registers:'); SB.Append(CRLF);
    SB.Append(StringOfChar('-', 45)); SB.Append(CRLF);

    case Kind of
      skLinuxX64, skMacOSX64:
      begin
        {$IF Defined(CPUX64)}
        // EL layout (see ECPUFmtOnly): two registers per line.
        SB.AppendFormat('RAX: %s   RDI: %s', [Hex16(S.Rax), Hex16(S.Rdi)]); SB.Append(CRLF);
        SB.AppendFormat('RBX: %s   RSI: %s', [Hex16(S.Rbx), Hex16(S.Rsi)]); SB.Append(CRLF);
        SB.AppendFormat('RCX: %s   RBP: %s', [Hex16(S.Rcx), Hex16(S.Rbp)]); SB.Append(CRLF);
        SB.AppendFormat('RDX: %s   RSP: %s', [Hex16(S.Rdx), Hex16(S.Rsp)]); SB.Append(CRLF);
        SB.AppendFormat('R8 : %s   R9 : %s', [Hex16(S.R8),  Hex16(S.R9)]);  SB.Append(CRLF);
        SB.AppendFormat('R10: %s   R11: %s', [Hex16(S.R10), Hex16(S.R11)]); SB.Append(CRLF);
        SB.AppendFormat('R12: %s   R13: %s', [Hex16(S.R12), Hex16(S.R13)]); SB.Append(CRLF);
        SB.AppendFormat('R14: %s   R15: %s', [Hex16(S.R14), Hex16(S.R15)]); SB.Append(CRLF);
        SB.AppendFormat('RIP: %s   FLG: %s', [Hex16(S.Rip), Hex16(S.Rflags)]); SB.Append(CRLF);
        SB.AppendFormat('EXP: %s   STK: %s', [Hex16(EXP_),  Hex16(STK_)]); SB.Append(CRLF);
        {$ENDIF}
      end;
      skMacOSArm64, skLinuxArm64:
      begin
        {$IF Defined(CPUARM64)}
        // ARM64 - EL has no defined format for ARM, emit a compact list of two.
        // X0..X27 in pairs (loop 0..13: the last pair is X26/X27); X28 + FP, LR/SP,
        // PC/CPSR follow explicitly. NB: 0..13, not 0..14 - X is [0..28], so X[29]
        // would read past the array (onto the Fp field).
        for I := 0 to 13 do
          SB.AppendFormat('X%-2d: %s   X%-2d: %s',
            [I*2, Hex16(S.X[I*2]), I*2+1, Hex16(S.X[I*2+1])]).Append(CRLF);
        SB.AppendFormat('X28: %s   FP : %s', [Hex16(S.X[28]), Hex16(S.Fp)]); SB.Append(CRLF);
        SB.AppendFormat('LR : %s   SP : %s', [Hex16(S.Lr),    Hex16(S.Sp)]); SB.Append(CRLF);
        SB.AppendFormat('PC : %s   CPSR: %.8x', [Hex16(S.Pc), S.Cpsr]);      SB.Append(CRLF);
        // The EL Viewer keeps a CPU section only if it contains 'EAX' or 'RAX'
        // (TLogFile.GetItem_CPU); ARM64 has neither, so this note carries the token.
        SB.Append('EAX/RAX: n/a on ARM64 - added only for EurekaLog Viewer compatibility'); SB.Append(CRLF);
        {$ENDIF}
      end;
    else
      SB.Append('(CPU arch not captured - signal info only)'); SB.Append(CRLF);
    end;

    SB.Append(CRLF);

    // ===== Stack / Memory Dump (EL format) =====
    // IMPORTANT: NO stray text between EXP/STK and the "Stack:" header - the EL
    // Viewer strictly expects an empty CRLF and then
    // "Stack:                       Memory Dump:". Our metadata
    // (Signal/Fault/Invocations/Note) goes into a separate "Crash Signal Info:"
    // section at the very end of the .el (see FormatSignalInfoSection).
    {$IF Defined(CPUX64) or Defined(CPUARM64)}
    if S.StackBaseAddr <> 0 then
    begin
      // Header row "Stack:" padded to 36 + "Memory Dump:" (EL ECPUFmt).
      SB.Append('Stack:                              Memory Dump:'); SB.Append(CRLF);
      // Dashes: 34 + 3 spaces + 83 (see EConsts.pas ECPUFmt for CPUX64).
      SB.Append(StringOfChar('-', 34));
      SB.Append('   ');
      SB.Append(StringOfChar('-', 83));
      SB.Append(CRLF);

      for I := 0 to 15 do
      begin
        SB.Append(FormatStackDumpRow(S, I));
        SB.Append(CRLF);
      end;
    end;
    {$ENDIF}

    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

type
  { Whom does the pending snapshot belong to, relative to the exception the
    report is being built for? Decided in CrashTakeAndFormatSnapshots. }
  TSnapshotAttribution = (
    saOwnFault,       // the snapshot IS this exception's hardware fault
    saForeignThread,  // captured on ANOTHER thread - a concurrent fault
    saStaleAddress);  // same thread, but RIP <> the reported exception address

{$IF Defined(CPUX64) or Defined(CPUARM64)}
procedure AppendSnapshotDumpLowercase(SB: TStringBuilder; const S: TSignalSnapshot);
// Forensic register/stack dump for a snapshot that must NOT be presented as the
// reported exception's CPU context (foreign thread / stale). Lives inside the
// "Crash Signal Info:" section. Register names are LOWERCASE on purpose: the EL
// Viewer locates its CPU tab positionally and claims a block only if it contains
// the literal 'EAX'/'RAX' (TLogFile.GetItem_CPU) - this dump must never be
// claimed as the exception's CPU state.
var
  I: Integer;
begin
  {$IF Defined(CPUX64)}
  SB.AppendFormat('    rip=%s  rsp=%s  rbp=%s', [Hex16(S.Rip), Hex16(S.Rsp), Hex16(S.Rbp)]); SB.Append(CRLF);
  SB.AppendFormat('    rax=%s  rbx=%s  rcx=%s', [Hex16(S.Rax), Hex16(S.Rbx), Hex16(S.Rcx)]); SB.Append(CRLF);
  SB.AppendFormat('    rdx=%s  rsi=%s  rdi=%s', [Hex16(S.Rdx), Hex16(S.Rsi), Hex16(S.Rdi)]); SB.Append(CRLF);
  SB.AppendFormat('    r8 =%s  r9 =%s  r10=%s', [Hex16(S.R8),  Hex16(S.R9),  Hex16(S.R10)]); SB.Append(CRLF);
  SB.AppendFormat('    r11=%s  r12=%s  r13=%s', [Hex16(S.R11), Hex16(S.R12), Hex16(S.R13)]); SB.Append(CRLF);
  SB.AppendFormat('    r14=%s  r15=%s  flg=%s', [Hex16(S.R14), Hex16(S.R15), Hex16(S.Rflags)]); SB.Append(CRLF);
  {$ELSEIF Defined(CPUARM64)}
  for I := 0 to 6 do
  begin
    SB.AppendFormat('    x%-2d=%s  x%-2d=%s  x%-2d=%s  x%-2d=%s',
      [I*4,   Hex16(S.X[I*4]),   I*4+1, Hex16(S.X[I*4+1]),
       I*4+2, Hex16(S.X[I*4+2]), I*4+3, Hex16(S.X[I*4+3])]);
    SB.Append(CRLF);
  end;
  SB.AppendFormat('    x28=%s  fp =%s  lr =%s', [Hex16(S.X[28]), Hex16(S.Fp), Hex16(S.Lr)]); SB.Append(CRLF);
  SB.AppendFormat('    sp =%s  pc =%s  cpsr=%.8x', [Hex16(S.Sp), Hex16(S.Pc), S.Cpsr]); SB.Append(CRLF);
  {$ENDIF}
  if S.StackBaseAddr <> 0 then
  begin
    SB.AppendFormat('    stack dump (%d bytes from sp=%s):',
      [STACK_DUMP_BYTES, Hex16(S.StackBaseAddr)]); SB.Append(CRLF);
    for I := 0 to 15 do
    begin
      SB.Append('    ');
      SB.Append(FormatStackDumpRow(S, I));
      SB.Append(CRLF);
    end;
  end;
end;
{$ENDIF}

function FormatSignalInfoSection(const S: TSignalSnapshot;
  const C: TConcurrentSignal; AAttribution: TSnapshotAttribution;
  AExceptAddr, AReportThreadID: UInt64): String;
// A separate "Crash Signal Info:" section - outside the EL format, the EL Viewer
// ignores it, but the text is human-readable and useful for diagnostics. Placed
// at the very end of the .el file, after all EL-known sections.
const
  SI_KERNEL = $80; // siginfo.si_code: kernel-originated fault (x86 #GP class) - no usable si_addr
var
  SB:  TStringBuilder;
  RIP: UInt64;
begin
  {$IF Defined(CPUX64)}
  RIP := S.Rip;
  {$ELSEIF Defined(CPUARM64)}
  RIP := S.Pc;
  {$ELSE}
  RIP := 0;
  {$ENDIF}

  SB := TStringBuilder.Create;
  try
    SB.Append('Crash Signal Info:'); SB.Append(CRLF);
    SB.Append(StringOfChar('-', 20));  SB.Append(CRLF);
    SB.AppendFormat('  Signal     : %s (code=%d)',
      [SignalNameOf(S.SignalNum), S.SignalCode]); SB.Append(CRLF);
    SB.AppendFormat('  Fault addr : %s', [Hex16(S.FaultAddr)]); SB.Append(CRLF);
    if (S.SignalNum = SIGSEGV) and (S.SignalCode = SI_KERNEL) then
    begin
      SB.Append('               (si_code=SI_KERNEL: #GP-class fault - the kernel reports no'); SB.Append(CRLF);
      SB.Append('               fault address, so the 0 above does NOT mean a nil dereference;'); SB.Append(CRLF);
      SB.Append('               typical cause is a non-canonical, i.e. wild/garbage, pointer)'); SB.Append(CRLF);
    end;
    SB.AppendFormat('  Invocations: %d  (crash-handler entries since the previous snapshot;',
      [S.InvocationCount]); SB.Append(CRLF);
    SB.Append('               faults converted by the RTL while the one-shot handler was'); SB.Append(CRLF);
    SB.Append('               uninstalled are not counted)'); SB.Append(CRLF);
    {$IF Defined(CPUX64) or Defined(CPUARM64)}
    if AAttribution = saForeignThread then
    begin
      SB.AppendFormat('  Note       : snapshot captured on ANOTHER thread (id=%d; reporting',
        [S.ThreadID]); SB.Append(CRLF);
      SB.AppendFormat('               thread id=%d) - a CONCURRENT hardware fault whose exception',
        [AReportThreadID]); SB.Append(CRLF);
      SB.Append('               did not produce this report (likely handled/swallowed by the'); SB.Append(CRLF);
      SB.Append('               app). The EL Registers section is omitted so the Viewer does'); SB.Append(CRLF);
      SB.Append('               not attribute a foreign CPU context to the exception in'); SB.Append(CRLF);
      SB.Append('               section 2; that thread''s context is preserved below.'); SB.Append(CRLF);
      AppendSnapshotDumpLowercase(SB, S);
    end
    else if AAttribution = saStaleAddress then
    begin
      SB.AppendFormat('  Note       : snapshot ip=%s does not match this exception''s address',
        [Hex16(RIP)]); SB.Append(CRLF);
      SB.AppendFormat('               (%s) - a STALE snapshot from an EARLIER hardware fault on',
        [Hex16(AExceptAddr)]); SB.Append(CRLF);
      SB.Append('               this thread (its exception was handled without a report). The'); SB.Append(CRLF);
      SB.Append('               EL Registers section is omitted; the stale context is kept'); SB.Append(CRLF);
      SB.Append('               below for reference.'); SB.Append(CRLF);
      AppendSnapshotDumpLowercase(SB, S);
    end
    else
    {$ENDIF}
    if GuessSnapshotIsSecondary(RIP, S.FaultAddr) then
    begin
      if (AExceptAddr <> 0) and (AExceptAddr = RIP) then
      begin
        SB.Append('  Note       : primary fault INSIDE a shared library - snapshot RIP matches'); SB.Append(CRLF);
        SB.Append('               this exception''s address (section 2), so a native lib faulted'); SB.Append(CRLF);
        SB.Append('               on data handed to it from our code. The backtrace stops at the'); SB.Append(CRLF);
        SB.Append('               library frames (no unwind info to cross them); the Registers'); SB.Append(CRLF);
        SB.Append('               section holds the fault''s own CPU state - inspect it for the'); SB.Append(CRLF);
        SB.Append('               bad pointer passed in.'); SB.Append(CRLF);
      end
      else
      begin
        SB.Append('  Note       : RIP in shared-lib range - this is a SECONDARY signal'); SB.Append(CRLF);
        SB.Append('               (caught inside the Pascal RTL / call-stack unwinder).'); SB.Append(CRLF);
        SB.Append('               Registers section omitted - it would show the unwinder,'); SB.Append(CRLF);
        SB.Append('               not the fault. Primary crash details are in section 2.'); SB.Append(CRLF);
      end;
    end
    else if (S.FaultAddr <> 0) and (S.FaultAddr = RIP) then
    begin
      SB.Append('  Note       : instruction-fetch fault (FaultAddr = RIP) - control flow'); SB.Append(CRLF);
      SB.Append('               jumped to a wild address (bad function pointer / smashed'); SB.Append(CRLF);
      SB.Append('               return address / corrupt vtable). The faulting frame has no'); SB.Append(CRLF);
      SB.Append('               symbol and the caller is dropped from the backtrace (unwind'); SB.Append(CRLF);
      SB.Append('               breaks at the wild RIP) - read the return addresses in the'); SB.Append(CRLF);
      SB.Append('               Stack dump above to locate the call site.'); SB.Append(CRLF);
    end;
    // A second fault that entered the handler while the snapshot above was still
    // pending. Location-only; named here instead of being silently dropped.
    if C.Captured = 1 then
    begin
      SB.AppendFormat('  Concurrent : %s (code=%d) at ip=%s, fault addr=%s, thread=%d',
        [SignalNameOf(C.SignalNum), C.SignalCode, Hex16(C.IP),
         Hex16(C.FaultAddr), C.ThreadID]); SB.Append(CRLF);
      SB.Append('               (a second hardware fault hit while the primary snapshot above'); SB.Append(CRLF);
      SB.Append('               was pending; only its location was recorded)'); SB.Append(CRLF);
    end;
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

procedure AppendRawCaptureKeys(var ASignalInfoSection: String;
  const AIncludeConcurrent: Boolean);
var
  Key: String;
begin
  if CrashRawGetCommittedKey(CRASH_RAW_SLOT_PRIMARY, Key) then
    ASignalInfoSection := ASignalInfoSection + CRLF +
      '  Raw Capture Key: ' + Key;
  if AIncludeConcurrent and
     CrashRawGetCommittedKey(CRASH_RAW_SLOT_CONCURRENT, Key) then
    ASignalInfoSection := ASignalInfoSection + CRLF +
      '  Concurrent Raw Capture Key: ' + Key;
end;

procedure CrashTakeAndFormatSnapshots(AExceptAddr: UIntPtr;
  out ARegistersSection, ASignalInfoSection: String);
var
  S: TSignalSnapshot;
  C: TConcurrentSignal;
  RIP, SelfID: UInt64;
  Attribution: TSnapshotAttribution;
begin
  ARegistersSection := '';
  ASignalInfoSection := '';
  if not TakeSnapshot(S, C) then Exit;
  {$IF Defined(CPUX64)}
  RIP := S.Rip;
  {$ELSEIF Defined(CPUARM64)}
  RIP := S.Pc;
  {$ELSE}
  RIP := 0;
  {$ENDIF}
  // Attribute the snapshot to the exception being reported BEFORE presenting it
  // as that exception's CPU state. The handler is one-shot (uninstalled until
  // the reporter re-arms it), so a pending snapshot can belong to a DIFFERENT,
  // already-swallowed fault: another thread's concurrent crash, or an earlier
  // fault on this thread riding a later soft raise. We run on the crashing
  // thread here (the report is built synchronously in it), so pthread_self is
  // the exception's thread identity; the address check mirrors the splice gate
  // in Crash.CallStack.ReportException (FaultAddr = AExceptionAddress).
  SelfID := CurrentThreadIdent;
  if (S.ThreadID <> 0) and (SelfID <> 0) and (S.ThreadID <> SelfID) then
    Attribution := saForeignThread
  else if (AExceptAddr <> 0) and (RIP <> 0) and (UInt64(AExceptAddr) <> RIP) and
          (not GuessSnapshotIsSecondary(RIP, S.FaultAddr)) then
    Attribution := saStaleAddress
  else
    Attribution := saOwnFault;
  // Emit the Registers section ONLY for a primary fault attributed to THIS
  // exception. A "secondary" snapshot (RIP in the shared-lib range) is not the
  // crash - it's a benign fault caught inside the Pascal RTL / call-stack
  // unwinder (e.g. _Unwind_Backtrace reading past the top stack frame); its
  // registers are the unwinder's, not the crash's, so they are noise -- UNLESS
  // the snapshot RIP equals this exception's address, which proves the snapshot
  // is the primary faulting instruction even when it sits in a shared library
  // (a native lib faulting on a bad pointer from our code); then the registers
  // are the fault's and are kept. A foreign
  // or stale snapshot is real but belongs to another fault - it moves into the
  // Signal Info section as a labeled dump. The Signal Info block is emitted
  // regardless (small, diagnostic; its Note explains any omission).
  if (Attribution = saOwnFault) and
     ((UInt64(AExceptAddr) = RIP) or
      (not GuessSnapshotIsSecondary(RIP, S.FaultAddr))) then
    ARegistersSection := FormatRegistersSection(S);
  ASignalInfoSection := FormatSignalInfoSection(S, C, Attribution,
    UInt64(AExceptAddr), SelfID);
  AppendRawCaptureKeys(ASignalInfoSection, C.Captured = 1);
end;

procedure CrashFormatRecoveredRaw(const ARaw: TCrashRawRecord;
  out ARegistersSection, ASignalInfoSection: String);
var
  EmptyConcurrent: TConcurrentSignal;
  SB: TStringBuilder;
begin
  ARegistersSection := '';
  ASignalInfoSection := '';
  if ARaw.PayloadKind = rpkPrimary then
  begin
    FillChar(EmptyConcurrent, SizeOf(EmptyConcurrent), 0);
    ARegistersSection := FormatRegistersSection(ARaw.Primary);
    ASignalInfoSection := FormatSignalInfoSection(ARaw.Primary,
      EmptyConcurrent, saOwnFault, CrashRawPrimaryIP(ARaw.Primary),
      ARaw.Primary.ThreadID);
    ASignalInfoSection := ASignalInfoSection + CRLF +
      '  Raw Capture Key: ' + ARaw.CaptureKey + CRLF +
      '  Recovery   : committed raw fallback converted during startup';
  end
  else if ARaw.PayloadKind = rpkConcurrent then
  begin
    SB := TStringBuilder.Create;
    try
      SB.Append('Crash Signal Info:').Append(CRLF);
      SB.Append(StringOfChar('-', 20)).Append(CRLF);
      SB.AppendFormat('  Concurrent : %s (code=%d) at ip=%s, fault addr=%s, thread=%d',
        [SignalNameOf(ARaw.Concurrent.SignalNum), ARaw.Concurrent.SignalCode,
         Hex16(ARaw.Concurrent.IP), Hex16(ARaw.Concurrent.FaultAddr),
         ARaw.Concurrent.ThreadID]).Append(CRLF);
      SB.Append('  Raw Capture Key: ').Append(ARaw.CaptureKey).Append(CRLF);
      SB.Append('  Recovery   : committed concurrent raw fallback converted during startup');
      ASignalInfoSection := SB.ToString;
    finally
      SB.Free;
    end;
  end;
end;

procedure CrashRecordMacOSSnapshot(const ARegs: TCrashMacOSRegs;
  ASignalNum, ASignalCode: Integer; AFaultAddr: UInt64;
  AStackBase: UInt64; AStackBytes: Pointer; AStackLen: Integer;
  AFaultThreadID: UInt64);
var
  ClaimEpoch: Integer;
begin
  TInterlocked.Increment(GFaultCount);
  TInterlocked.Increment(GSignalSnapshot.InvocationCount);
  // Entry-time epoch, before any claim attempt (see CrashSignalHandler).
  ClaimEpoch := GSnapshotEpoch;
  // Capture only the FIRST exception (as the POSIX handler does) - a later
  // secondary fault must not overwrite the primary registers.
  if TInterlocked.CompareExchange(GSignalSnapshot.Claimed, 1, 0) = 0 then
  begin
    {$IF Defined(CPUARM64)}
    GSignalSnapshot.Kind       := Ord(skMacOSArm64);
    {$ELSE}
    GSignalSnapshot.Kind       := Ord(skMacOSX64);
    {$ENDIF}
    GSignalSnapshot.SignalNum  := ASignalNum;
    GSignalSnapshot.SignalCode := ASignalCode;
    GSignalSnapshot.FaultAddr  := AFaultAddr;
    GSignalSnapshot.ThreadID   := AFaultThreadID;
    GSignalSnapshot.StackBaseAddr := 0;
    Move(GZeroStackBytes[0], GSignalSnapshot.StackBytes[0],
      STACK_DUMP_BYTES);
    {$IF Defined(CPUX64)}
    GSignalSnapshot.Rax := ARegs.Rax;  GSignalSnapshot.Rbx := ARegs.Rbx;
    GSignalSnapshot.Rcx := ARegs.Rcx;  GSignalSnapshot.Rdx := ARegs.Rdx;
    GSignalSnapshot.Rdi := ARegs.Rdi;  GSignalSnapshot.Rsi := ARegs.Rsi;
    GSignalSnapshot.Rbp := ARegs.Rbp;  GSignalSnapshot.Rsp := ARegs.Rsp;
    GSignalSnapshot.R8  := ARegs.R8;   GSignalSnapshot.R9  := ARegs.R9;
    GSignalSnapshot.R10 := ARegs.R10;  GSignalSnapshot.R11 := ARegs.R11;
    GSignalSnapshot.R12 := ARegs.R12;  GSignalSnapshot.R13 := ARegs.R13;
    GSignalSnapshot.R14 := ARegs.R14;  GSignalSnapshot.R15 := ARegs.R15;
    GSignalSnapshot.Rip := ARegs.Rip;  GSignalSnapshot.Rflags := ARegs.Rflags;
    GSignalSnapshot.Cs  := ARegs.Cs;
    {$ELSEIF Defined(CPUARM64)}
    for var I := 0 to 28 do
      GSignalSnapshot.X[I] := ARegs.X[I];
    GSignalSnapshot.Fp := ARegs.Fp;  GSignalSnapshot.Lr := ARegs.Lr;
    GSignalSnapshot.Sp := ARegs.Sp;  GSignalSnapshot.Pc := ARegs.Pc;
    GSignalSnapshot.Cpsr := ARegs.Cpsr;
    {$ENDIF}
    // Stack dump (read SAFELY by the caller, e.g. via vm_read_overwrite). It lets
    // the EL Viewer recognise the full "Registers:" + "Stack:/Memory Dump"
    // section - without the Stack Dump the Viewer's CPU tab stays blank even
    // though the registers are in the .el text.
    GSignalSnapshot.StackBaseAddr := AStackBase;
    if (AStackBase <> 0) and (AStackBytes <> nil) and (AStackLen > 0) then
    begin
      if AStackLen > STACK_DUMP_BYTES then AStackLen := STACK_DUMP_BYTES;
      Move(AStackBytes^, GSignalSnapshot.StackBytes[0], AStackLen);
    end;
    TInterlocked.Exchange(GSignalSnapshot.Captured, 1); // publish after fill
    CrashRawBeginSlot(CRASH_RAW_SLOT_PRIMARY);
    CrashRawCommitPrimary(GSignalSnapshot);
  end
  else if TInterlocked.CompareExchange(GConcurrentSignal.Claimed, 1, 0) = 0 then
  begin
    // Same policy as the POSIX handler: a SECOND fault while the primary
    // snapshot is pending is recorded location-only, so the report can name it.
    GConcurrentSignal.Epoch      := ClaimEpoch;
    GConcurrentSignal.SignalNum  := ASignalNum;
    GConcurrentSignal.SignalCode := ASignalCode;
    GConcurrentSignal.FaultAddr  := AFaultAddr;
    {$IF Defined(CPUARM64)}
    GConcurrentSignal.IP         := ARegs.Pc;
    {$ELSE}
    GConcurrentSignal.IP         := ARegs.Rip;
    {$ENDIF}
    GConcurrentSignal.ThreadID   := AFaultThreadID;
    TInterlocked.Exchange(GConcurrentSignal.Captured, 1);
    CrashRawBeginSlot(CRASH_RAW_SLOT_CONCURRENT);
    CrashRawCommitConcurrent(GConcurrentSignal);
  end;
end;

procedure RefreshFaultSignalMasks;
begin
  if GInstalled then
    CrashInstallSignalHandlers;
end;

initialization
  CrashThreadCaptureSetSignalRefresh(RefreshFaultSignalMasks);

finalization
  CrashThreadCaptureSetSignalRefresh(nil);

{$ELSE}  // not CRASH_SIGCAP -> no-op stubs

procedure CrashInstallSignalHandlers;            begin end;
function CrashSignalHandlersInstalled: Boolean;  begin Result := False; end;
function CrashSignalHandlersArmed: Boolean;      begin Result := False; end;
function CrashSignalFaultCount: Integer;         begin Result := 0; end;
procedure CrashNoteExceptionRaised(AStackInfo: Pointer);  begin end;
procedure CrashNoteExceptionReleased(AStackInfo: Pointer); begin end;
function  CrashExceptionOwnsPendingFault(AStackInfo: Pointer): Boolean; begin Result := False; end;
function CrashRegisterAltStackForCurrentThread: TCrashAltStackState;
begin
  Result := casNotRequired;
end;
procedure CrashUnregisterAltStackForCurrentThread; begin end;
function  CrashHasSignalSnapshot: Boolean;       begin Result := False; end;
procedure CrashDiscardPendingSnapshot;           begin end;
function  CrashPrimaryFaultAddr(out AAddr: UIntPtr): Boolean; begin AAddr := 0; Result := False; end;
function  CrashPrimaryFaultCallerAddr(out ACaller: UIntPtr): Boolean; begin ACaller := 0; Result := False; end;
procedure CrashTakeAndFormatSnapshots(AExceptAddr: UIntPtr;
  out ARegistersSection, ASignalInfoSection: String);
begin
  ARegistersSection := '';
  ASignalInfoSection := '';
end;
procedure CrashFormatRecoveredRaw(const ARaw: TCrashRawRecord;
  out ARegistersSection, ASignalInfoSection: String);
begin
  ARegistersSection := '';
  ASignalInfoSection := '';
end;
procedure CrashRecordMacOSSnapshot(const ARegs: TCrashMacOSRegs;
  ASignalNum, ASignalCode: Integer; AFaultAddr: UInt64;
  AStackBase: UInt64; AStackBytes: Pointer; AStackLen: Integer;
  AFaultThreadID: UInt64); begin end;
function CrashContextInstructionPointer(AContext: Pointer): UInt64; begin Result := 0; end;

{$ENDIF}

end.
