---
lastmod: "2026-12-05T08:19:00.0000000+00:00"
author: patrick
categories:
- programming
date: "2026-12-11T00:00:00.0000000+00:00"
title: A deterministic .NET runtime for simulation testing (F# Advent Calendar)
summary: "WoofWare.PawPrint is a fully deterministic .NET runtime which you can use to diagnose flaky tests."
---

*Day 11 of the [F# Advent Calendar](https://sergeytihon.com/2026/10/25/f-advent-calendar-in-english-2026/). The theme tune for this post is [Piano Phase by Steve Reich](https://www.youtube.com/watch?v=wNVzDGnkbDI).*

WoofWare.PawPrint is a .NET runtime, written in F#, in which every source of nondeterminism (time, thread scheduling, the filesystem, randomness, the network, etc) is controlled.
It takes an unmodified .NET program (unlike [Coyote](https://microsoft.github.io/coyote/)), and executes it deterministically; its seeds are replayable, so you can automatically find particular behaviours/bugs and step through your program's execution to replay them.

At work, my team's main product had a couple of flaky tests which I couldn't be bothered to diagnose.
Obviously the right answer was therefore to write a .NET runtime instead, which would allow me to perform [deterministic simulation testing](https://antithesis.com/docs/resources/deterministic_simulation_testing/).

And after a year and a half of work, it diagnosed three real-life flaky tests in an extremely nontrivial system, in about five minutes!
The result in each case was a complete replayable execution history in which the test succeeded, and another history in which the test failed, such that one could examine exactly why the program was behaving differently.
(One case actually exposed that the system under test was incompletely specified.
We were asserting a specific behaviour, but in fact two different behaviours were consistent with the overall intended design, and the system only accidentally made a choice between those behaviours via an unintended dependency on the passage of time.)

It runs real programs: I've tested it against an ASP.NET server and client over a simulated network, System.Text.Json, Moq, Fantomas.
It's quite slow (but that matters less when it's deterministic), somewhat incomplete, and its API is currently quite Claude-shaped, so don't get too attached to it because I'm probably going to rearchitect it before releasing v1.0.

The system is composed of a [deterministic POSIX kernel](https://github.com/Smaug123/WoofWare.PosixKernel/) and the [deterministic .NET runtime](https://github.com/WoofWare/WoofWare.PawPrint/) built on top of it.

## Examples

See the appendix for how to reproduce these examples.

### `Async.AwaitTask` cancellation

`Async.AwaitTask` has a surprising property: once it has started waiting for the task, it ignores the cancellation of the `async` it's running in.
It [checks the cancellation token once](https://github.com/dotnet/fsharp/blob/2cb9ee0a5d63b52ad7bfbd9364b90b991a26fd72/src/FSharp.Core/async.fs#L2213-L2221), when it starts, and then just attaches a continuation to the task.

That means cancelling the `async` doesn't do anything until the underlying task completes.

Here's a program which is supposed to shut down cleanly:

```fsharp
open System.Threading
open System.Threading.Tasks

[<EntryPoint>]
let main _ =
    use shutdown = new CancellationTokenSource ()
    let reply = TaskCompletionSource<int> ()

    // The "server" answers the request, unless it has already been told to shut down.
    let server =
        Task.Run (fun () ->
            if not shutdown.IsCancellationRequested then
                reply.TrySetResult 42 |> ignore
        )

    let client = async { return! Async.AwaitTask reply.Task }

    let clientTask = Async.StartAsTask (client, cancellationToken = shutdown.Token)

    // Shut everything down. Surely either the client has an answer,
    // or it gets cancelled in response!
    shutdown.Cancel ()

    let exitCode =
        try
            clientTask.Wait ()
            0
        with _ ->
            1

    server.Wait ()
    exitCode
```

On my machine, CoreCLR exited with code 1 (the client was cancelled) 40 times out of 40.
But there are actually three possible outcomes:

* The client hasn't yet started waiting when the shutdown happens. Then the initial "am I cancelled?" check in the client's `AwaitTask` fires, and the program exits with code 1.
* The client starts waiting and the server decides to reply, then the shutdown happens. Then the client gets an answer and the program exits with code 0.
* The client starts waiting, then the shutdown happens, then the server checks the shutdown and decides not to reply. Then the client is never cancelled, and the program hangs forever.

PawPrint's default simulated machine has only one CPU, so for this one I used `{ KernelConfig.Default with ProcessorCount = 4 }`.
With that configuration, thread-scheduler seed 1 exits with code 0, seed 2 exits with code 1, and seed 143 raises a "Guest deadlocked" error identifying the `clientTask.Wait ()` line (see the next example).

### Deadlock detection

[`MailboxProcessor`](https://fsharp.github.io/fsharp-core-docs/reference/fsharp-control-fsharpmailboxprocessor-1.html) is a lightweight implementation of the [actor model](https://en.wikipedia.org/wiki/Actor_model) in FSharp.Core, but it's got one particular sharp edge: if a mailbox body throws, then the mailbox dies, and you only learn about this if you've hooked something up to the mailbox's `Error` channel.

Here's a program which deterministically hangs on CoreCLR.

```fsharp
type Message =
    | Add of int
    | Get of AsyncReplyChannel<int>

[<EntryPoint>]
let main _ =
    let agent =
        MailboxProcessor.Start (fun inbox ->
            let rec loop total =
                async {
                    match! inbox.Receive () with
                    | Add n ->
                        if n < 0 then
                            failwith "negative numbers not supported"
                        return! loop (total + n)
                    | Get reply ->
                        reply.Reply total
                        return! loop total
                }

            loop 0
        )

    agent.Post (Add 1)
    agent.Post (Add -1)
    agent.Post (Add 2)
    printfn "Total: %d" (agent.PostAndReply Get)
    0
```

If you run it with PawPrint, instead of hanging, it reports "Guest deadlocked during execution":

```
Guest deadlocked during execution. Stuck: thread 0 (BlockedOnWaitHandle (WaitHandleId 4, None,
  Alertable)) in System.Private.CoreLib.WaitHandle.WaitOneCore at IL offset 8, called 4 frames out from
  FSharp.Core.ResultCell`1.TryWaitForResultSynchronously at IL offset 55
  (F:\1\s\src\fsharp\src\FSharp.Core\async.fs:1063); thread 2
  (BlockedOnWaitHandle (WaitHandleId 2, None, Alertable)) in System.Private.CoreLib.WaitHandle.WaitOneCore
  at IL offset 8
```

Obviously this particular one is deterministic on CoreCLR too, but PawPrint doesn't even hang: it just identifies the problem.

### Time as a synchronisation primitive

[Time is not a synchronisation primitive](https://xeiaso.net/blog/nosleep/)!
It's almost never correct to wait for some time to pass in the hope that this has caused some other part of the system to enter some state.
At work we have a joke that [Jenkins](https://www.jenkins.io/) is an adversarial thread scheduler, because tests fail much more frequently in CI vs locally if they're trying to take dependencies on the passage of time happening in specific coordinated ways across the program.

Here's a flaky test:

```fsharp
open System.Threading

[<EntryPoint>]
let main _ =
    let total = ref 0

    let agent =
        MailboxProcessor.Start (fun inbox ->
            let rec loop () =
                async {
                    let! n = inbox.Receive ()
                    total.Value <- total.Value + n
                    return! loop ()
                }

            loop ()
        )

    agent.Post 1
    agent.Post 2

    // Give the agent time to process the messages.
    Thread.Sleep 100

    if total.Value = 3 then 0 else 1
```

On my machine, CoreCLR returned `0` 50 times in a row.

Under PawPrint's default configuration (where the virtual clock only advances when instructions are executed, plus skipping forward to the next timer when every thread is blocked), it also passed 200 seeds.
But you can tell PawPrint to jitter the clock, jumping forward onto outstanding deadlines at random:

```fsharp
{ KernelConfig.Default with
    ClockJitter = ClockJitterStrategy.EagerDeadlines (seed = 17UL, probability = 0.0001, maxOvershootTicks = 0L)
}
```

With that jitter, and seeding the thread-scheduler with seed 3 (`PctSeed = Some 3UL`), the program now exits with code 1, because the clock jumped to or past the `Thread.Sleep 100` deadline before the mailbox had finished processing the messages.
This failure is deterministic and repeatable!
(By contrast, with the same jitter but at thread-scheduler seed 1, the program exits with code 0; and at thread-scheduler seed 3 with no jitter, it also exits with code 0.)

### `printfn` is not thread-safe

```fsharp
[<EntryPoint>]
let main _ =
    [ 1..2 ]
    |> List.map (fun i -> async { printfn "Worker %d finished" i })
    |> Async.Parallel
    |> Async.RunSynchronously
    |> ignore

    0
```

On my machine, CoreCLR garbled the output in 137 out of 300 runs, most commonly like this:

```
Worker Worker 1 finished2 finished

```

With the `{ KernelConfig.Default with ProcessorCount = 4 }` configuration, PawPrint with thread-scheduler seed 1 produces:

```
Worker Worker 1 finished
2 finished
```

while seed 3 produces the intended output.

### Cyclic module initialisation

This is a fun and extremely spooky thing Claude suggested would be an interesting test case for PawPrint, and it arises from how the F# compiler represents modules and static `let`-bindings on classes.

Here's a library called `Lib`, consisting of a single file `Modules.fs`:

```fsharp
namespace Lib

type Config () =
    static let myField : string = "hello"
    static member MyProperty = myField

module Messages =
    let welcomeProperty : string = Config.MyProperty + ", world"
```

And here's a program which uses it from two threads (it's a separate project with a `ProjectReference` to `Lib`; both projects are pinned as described in the appendix, except that `Lib` has no `OutputType`):

```fsharp
open System.Threading
open Lib

[<EntryPoint>]
let main _ =
    let t1 = Thread (fun () -> stdout.WriteLine ("greeting: " + Config.MyProperty))
    let t2 = Thread (fun () -> stdout.WriteLine ("welcome: " + Messages.welcomeProperty))
    t1.Start ()
    t2.Start ()
    t1.Join ()
    t2.Join ()
    0
```

About one run in ten on CoreCLR, this crashes:

```
Unhandled exception. System.InvalidOperationException: The static initialization of a file or type resulted in static data being accessed recursively before it was fully initialized.
```

Even though nothing is recursive!

What's happening here is:

* The F# compiler renders the `static let` in `Config` as a static field, which gets initialised not by `Config`'s static constructor as you might expect, but by the static constructor of a special `<StartupCode$Lib>.$Modules` class.
* `Messages.welcomeProperty` is a static property on the `Messages` class, but again it is not initialised by `Messages` but by `<StartupCode$Lib>.$Modules`; `Messages.welcomeProperty` simply reads its value out of `$Modules` whenever you access it.

Therefore:
* The static constructor of the `$Modules` class stores a value (which `Messages.welcomeProperty` is a thin getter for) which can only be computed by reading `Config.MyProperty` and hence by reading `Config.myField`, so it must run the static constructor of `Config` to gain access to that static field.
* The static constructor of `Config` accesses `$Modules` (invoking it to populate `Config.myField`), which means it must run the `$Modules` static constructor.

This is a cyclic dependency, which is why the exception message says "accessed recursively".
If one thread starts initialising `Config` while another thread is initialising `$Modules`, then `Config` must wait for `$Modules` (so that `Config.myField`'s value can be computed and then placed in `myField`), but `$Modules` must wait for `Config` (so that the field corresponding to the contents of `Messages.welcomeProperty` can initialise, accessing `Config.MyProperty` which touches the static `Config.myField`).

[ECMA-335](https://ecma-international.org/publications-and-standards/standards/ecma-335/) (section II.10.5.3.3) requires the runtime not to deadlock on this cyclic dependency.
Instead, one thread proceeds and sees the type in a partially-initialised state.
The F# compiler inserted guards to turn this immediately into a crash.

PawPrint finds this crash at thread-scheduler seed 276 (while at seed 1, the guest runs successfully):

```
welcome: hello, world
crit: Program[0]
      Unhandled exception in guest: System.InvalidOperationException: The static initialization of a file or type resulted in static data being accessed recursively before it was fully initialized.
         at FSharp.Core.IntrinsicFunctions.FailStaticInit at IL offset 25
         at Lib.Config.get_MyProperty at IL offset 10
         at App.t1@6.Invoke at IL offset 10
         at System.Private.CoreLib.StartHelper.RunWorker at IL offset 31
         at System.Private.CoreLib.StartHelper.Run at IL offset 40
         at System.Private.CoreLib.Thread.StartCallback at IL offset 13
```

### Other examples

If you haven't played [Deadlock Empire](https://deadlockempire.github.io/), you should!
It's a little game which has you playing the role of the thread scheduler trying to break small buggy programs.
Some scenarios inspired by Deadlock Empire are [concretely tested](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/TestConcurrencyBugs.fs#L359) in PawPrint's tests, to prove that PawPrint can find the bug.
Here's [a C# example which requires the passage of time](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/sourcesConcurrencyBugs/JoinTimeoutIgnored.cs) to find; here's [a classic lost-update bug](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/sourcesConcurrencyBugs/LostUpdate.cs).

## Nondeterminism which is controlled

*Everything.* (It's a bug if not.) For example:

* [The passage of time](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint/EmulatedKernel.fs#L150). Out of the box, you choose between a machine that is running instructions at a constant rate, or a machine that jumps the clock forward to any outstanding .NET timer plus some deterministic jitter. Alternatively, you can decide [exactly how you're going to move time](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint/EmulatedKernel.fs#L209) at every tick, though that's extremely clunky.
* Facts about the operating system, which you control through the WoofWare.PosixKernel library. For example, signals, filesystem contents, the network, environment variables, PIDs. You should be able to mimic an arbitrarily faulty network to test a multiprocess .NET system, for example, though I've not actually tried injecting network faults, so caveat emptor even more than the rest of it.

Things which are hard for you to control, but which are deterministically handled by the library:

* [Randomness](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint/EmulatedKernel.fs#L606). It would be a small change to make this configurable, but there are currently no helpers to let you seed the .NET runtime's pseudorandom number generator or to control the bytes which flow out of `/dev/random`.
* [Thread scheduling](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint/Scheduler.fs).
* [Maths libraries](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint/DeterministicMath.fs) (did you know that POSIX doesn't fully specify the behaviour of trig functions, and in fact they routinely differ across platforms?).

Things which you can't control because they are completely unimplemented:

* Finalizers, which we don't run at all. (This is, as far as I can tell, permitted by the spec, although it's a bit odd.)
* The GC is unimplemented except insofar as the standard library required it (e.g. `ArrayPool` checks memory pressure, so we had to magic up a memory pressure number; but you can't trigger a GC, for example).
* The memory model of the runtime is extremely strong: it's sequentially consistent, so e.g. `volatile` is a no-op for us, I think you can't get torn struct writes, and PawPrint doesn't explore some of the spookier behaviours you can get when you forget a barrier (particularly on ARM). At some point I'd like to relax this, but it's very low on the priority list.
* I would like to implement a poison-value system so that the use of uninitialised memory can be fully tracked, but right now uninitialised memory is just the byte `0xCD`. (This is actually relevant, sadly: when System.Text.Json serialises F# records, it unnecessarily reads uninitialised stack memory, though it doesn't do anything with the resulting undefined value.)

Notably, there are some things you might feel like you should be able to control, but the design of .NET doesn't let you.
For example, we don't give you an out-of-the-box way to "pretend that there was a hash collision" to explore the behaviour of an algorithm in that particular pathological case, because `GetHashCode` is deterministic (once the .NET runtime has obtained some entropy on startup, anyway) and PawPrint faithfully executes deterministic code.
PawPrint won't let you skip the hard work of manufacturing a genuine hash collision, though I guess you could use PawPrint as a debugger and manually reach into the runtime's state, editing the local variable registers to pretend that the calls had the outputs you wanted.

## Overall design

*This section is a recap from [the announcement in June]({{< ref "2026-06-04-announcing-woofware-pawprint" >}}), when the project was much less complete.*

Design goals are correctness, replayability, and being a foundation on which to build further tools.
Explicit non-goals include speed.

PawPrint is built to enable time-travel debugging and perfect control over history.
To that end, it maintains an extremely rich internal model of the IL machine.
Everything is provenance-tracked; every pointer [knows what object/field/method/whatever it's pointing to](https://github.com/WoofWare/WoofWare.PawPrint/blob/11f0fe7cc39dda210038b4b13b5002fb59c61fed/WoofWare.PawPrint/NativeIntSource.fs#L340), and [every pointer into raw bytes knows](https://github.com/WoofWare/WoofWare.PawPrint/blob/11f0fe7cc39dda210038b4b13b5002fb59c61fed/WoofWare.PawPrint/ManagedPointerSource.fs#L595) whether it's e.g. "a projection of object Foo into raw bytes" vs "just a bunch of bytes the user gave me".
All [arithmetic results know](https://github.com/WoofWare/WoofWare.PawPrint/blob/11f0fe7cc39dda210038b4b13b5002fb59c61fed/WoofWare.PawPrint/CliNumericType.fs#L73) whether they are "a sum of raw integers" or "a difference of pointers within the same array" or whatever.

The internal data structures are almost entirely [persistent](https://en.wikipedia.org/wiki/Persistent_data_structure).
.NET's poor support for persistent data structures is one of the main reasons PawPrint is very slow - so much allocation! - but the decision to ban mutation made a whole load of problems simply go away.
For example, the performance optimisation "run the program [up to a certain point](https://github.com/WoofWare/WoofWare.PawPrint/blob/a24d779ef419d2df546c2ce99cf4fce74404279b/WoofWare.PawPrint/Program.fs#L501), and then [explore schedules from there](https://github.com/WoofWare/WoofWare.PawPrint/blob/a24d779ef419d2df546c2ce99cf4fce74404279b/WoofWare.PawPrint/Program.fs#L570)" was trivial to implement, because program state can be trivially snapshotted.

The project is built in layers:

* WoofWare.PosixKernel is a standalone POSIX kernel.
* We implement the .NET Platform Abstraction Layer (e.g. the runtime's `libSystem.Native`) as a collection of pass-throughs to a WoofWare.PosixKernel instance.
* The managed code in the [BCL](https://en.wikipedia.org/wiki/Standard_Libraries_(CLI)#Base_Class_Library) calls into `libSystem.Native` from managed IL, and is generally emulated exactly as if it were library code (rather than being somehow baked into PawPrint), though there [are places](https://github.com/dotnet/runtime/blob/6d574553e558082e62acb45eec182efb57f44762/src/libraries/System.Private.CoreLib/src/System/Numerics/Vector.cs#L26) where we blur into what a rudimentary JIT might do, because the shipped IL won't execute correctly. (This was an early bug in PawPrint on the way to `Console.WriteLine`, where PawPrint went into an infinite recursion because that's what the IL said should happen! The BCL assumed a JIT would replace the looping implementation with a terminating one.)

## What it can do

It's been able to do the following for a while:

* Multithreading, `Task.Run`, `Async.RunSynchronously`. This was the whole point of the project!
* Low-level synchronisation primitives like [`Monitor`](https://github.com/WoofWare/WoofWare.PawPrint/blob/24c6fdb3c7d50a94cfed329a216b1fba89d13155/WoofWare.PawPrint.Test/sourcesPure/MonitorWaitReentrant.cs#L33).
* IO with files and the console. Much of `System.IO` works, using the in-memory simulated kernel you get from WoofWare.PosixKernel.

There's also a rudimentary [debugger](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint.App/Program.fs#L20) which you can use to perform time-travel debugging, though it's not published to NuGet.

But the most interesting features are new since June!

* Networking. Here's a simulated [ASP.NET client](https://github.com/WoofWare/WoofWare.PawPrint/blob/24c6fdb3c7d50a94cfed329a216b1fba89d13155/WoofWare.PawPrint.Test/sourcesAspNet/AspNetTwoProcessClient.cs) and [server](https://github.com/WoofWare/WoofWare.PawPrint/blob/24c6fdb3c7d50a94cfed329a216b1fba89d13155/WoofWare.PawPrint.Test/sourcesAspNet/AspNetTwoProcessServer.cs), [running as two processes on one simulated machine](https://github.com/WoofWare/WoofWare.PawPrint/blob/24c6fdb3c7d50a94cfed329a216b1fba89d13155/WoofWare.PawPrint.Test/TestAspNetTwoProcess.fs#L255). This is extremely slow at the moment, though it has improved a little: I believe that that integration test currently takes something like 5mins.
* Dynamic code generation. FakeItEasy, Moq, NSubstitute all work except in increasingly contrived scenarios; the emitted IL just gets interpreted like any other IL.
* Reflection. System.Text.Json and Newtonsoft.Json both work.
* .NET 11's runtime async.

Just to check, I ran [Fantomas](https://github.com/fsprojects/fantomas) under PawPrint.
It was very slow (last time I ran it, it was ten minutes to check that a short four-line file was formatted), but it worked!

## What it can't do

If you go looking, you will certainly find there are parts of the standard library which bottom out in native code that I haven't yet implemented.
You may even find that these cases are *common*; do let me know if you hit any, and I can prioritise them.
I haven't yet designed a system which lets you work around the absence yourself, because all the options seem quite bad.
In a similar vein, P/Invoke into user libraries isn't yet supported.

I know of no standard .NET test runners which PawPrint can yet execute out of the box, so I expect you'll have to host PawPrint inside a unit test if you want `dotnet test` to work - you probably can't just point PawPrint at a test executable.
For example, NUnit refuses to run single-file applications (which PawPrint currently models).
Theoretically TUnit might work, but they don't support tests which are static members on a class, which is idiomatically how I would write tests in F#, so I haven't tried it.

PawPrint is not fast.
Currently a basic `printfn "%A" 3` is about 15s, although that is a deceptively complex program and a large amount of it is waste while creating the `Console.Out` object.
(I expect the main use-case of PawPrint is to sweep across seeds to find specific behaviours of a program; it's much faster to sweep across N seeds than to run PawPrint N times, because PawPrint can reuse a bunch of work.)

## How thread exploration works

PawPrint uses a variant of [Probabilistic Concurrency Testing](https://www.microsoft.com/en-us/research/wp-content/uploads/2016/02/asplos277-pct.pdf) when scheduling threads, in an attempt to maximise the exploration of "interesting" thread orderings.
(Standard PCT comes with numerical guarantees of "if there is a bug that can be found with an interleaving of some depth, then we will find it with some probability"; PawPrint's doesn't attempt to give guarantees because it's intended to operate on *extremely* long programs where those guarantees were uselessly small anyway.)

Here's the [scheduling algorithm](https://github.com/WoofWare/WoofWare.PawPrint/blob/24c6fdb3c7d50a94cfed329a216b1fba89d13155/WoofWare.PawPrint/Scheduler.fs#L275) at the moment.
The point is that we want to *allow* explorations where the runtime switches from any thread to any other thread at any time, but we don't want to *mandate* switching threads all the time.
We'd like to switch threads frequently around mutations of global state, for example, but we don't need to switch during long runs of side-effect-free instructions.
So each opcode has a coarse "interestingness": accesses of fields or array elements [are interesting](https://github.com/WoofWare/WoofWare.PawPrint/blob/9bb3d0d10384c380ca5dc23e012f565f4cfde540/WoofWare.PawPrint.Semantics/ContextSwitchPrior.fs#L243), but `nop` or certain comparison operations [are very boring](https://github.com/WoofWare/WoofWare.PawPrint/blob/9bb3d0d10384c380ca5dc23e012f565f4cfde540/WoofWare.PawPrint.Semantics/ContextSwitchPrior.fs#L77).
(Some comparisons like `ceq` can depend on the numerical value of pointers, which can require the virtual machine to materialise them into an address space, which changes the state of the machine; so those comparisons are actually somewhat "interesting"! But that's an artefact of how PawPrint avoids maintaining pointers as integers as far as possible, not something visible to the guest program per se.)

A thread can be blocked if e.g. it's waiting for a timer or some external effect like a `Monitor` being freed up, in which case it doesn't take part in scheduling at all until it becomes unblocked.
So we only consider the "runnable" threads in the scheduling algorithm (and we report a deadlock if all threads are mutually blocked on each other).

Every thread gets a priority at random the first time it becomes runnable while there's more than one choice of what to run, and the algorithm repeatedly selects the highest-priority runnable thread to run, as follows:

* Look at the upcoming IL operation on the currently running thread.
* With some probability based on how "interesting" we think that operation is, resample the priority of the current thread. (This may end up with the thread staying at the same priority or a higher priority, in which case priorities effectively don't change, because it's already the highest-priority thread.)
* Execute the upcoming operation of whatever thread is *now* highest-priority after the resampling.

So if the currently-running thread is about to do a "boring" operation, its priority probably stays the same, so we probably stay on this thread (since it was already the highest-priority thread); if it's about to do an "interesting" operation, there's a decent chance that we select a new thread and do that instead.
If we end up with a bunch of threads competing with "interesting" operations, this should tend to select pretty randomly between them.

I'm sure it's possible to do better than this algorithm - it's very naive! - but it's been extremely effective in my testing, so I haven't put any further effort into it.

## How it was built

In the beforetimes (that is, early 2025), I spent months of my spare time on this.
LLMs were totally unable to write the code when I started, so I wrote the overall architecture and the first IL interpretations entirely by hand, getting as far as a basic object model and a tiny fragment of the BCL.

Gradually the LLMs became better, and there was a time when Gemini 2.5 Pro was the most helpful model, because of its long context that allowed me to use it as a fuzzy search engine over the ECMA specification of the CLR.

Then LLMs got actually good, and in the subsequent years I spent at least tens of thousands of API-pricing-equivalent dollars of Claude and GPT models.
(It might even have been hundreds of thousands of dollars, but Claude Code makes it pretty hard to know.)
`Console.WriteLine("Hello, world")` was [achieved by](https://github.com/WoofWare/WoofWare.PawPrint/pull/622) Claude Opus 4.7 in May 2026.
By the release of Claude Opus 5.5, I had pretty much handed over the reins completely, and Opus 5.5 [achieved](https://github.com/WoofWare/WoofWare.PawPrint/pull/1846) a reasonably idiomatic ASP.NET server and client communicating with reflective JSON across a simulated network in October 2026.
(I wanted the project to be completed within my lifetime, and there was simply no way that would happen without either commissioning a decently-sized software consultancy for a year or giving the whole thing to LLMs.)

This project is particularly LLM-suited because there is a reference implementation (CoreCLR itself, [its own bugs](https://github.com/dotnet/runtime/issues/137460) notwithstanding) and a spec (ECMA-335).
I ship [thousands of tests](https://github.com/WoofWare/WoofWare.PawPrint/tree/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint.Test/sourcesPure) that automatically run specific programs under .NET 10, .NET 11, and PawPrint, to check that they have the same output; these are mostly C# because it's a little "closer to the metal" so it makes it easier to isolate specific runtime behaviours, but there are nontrivial F# programs there too.

(Float maths in particular is a rich source of bugs in .NET, by the way.
Did you know that if you obtain a `Nullable<float>` by reflective access to a field, at high optimisation levels the JIT converts a [signalling NaN](https://en.wikipedia.org/wiki/NaN#Signaling_NaN) into a quiet NaN?
These bugs are thankfully much rarer than they used to be, I say as someone who has worked in a .NET quant finance shop for over eight years.)

I am now in the process of beating WoofWare.PosixKernel into a less visibly-Claude-brained shape before releasing it at version 1.0, but that's already a pretty large task; I'm finding that the models made a bunch of bizarre architectural decisions that I am slowly fixing along the way.
I expect WoofWare.PawPrint itself to have the same problems but much worse, so v1.0 is going to be a long time off for that too.

So please do use the project, but I would avoid sinking lots of human effort into integrating with its APIs or trying to understand the surface, because I'm expecting to change it all as I review it.

## Ongoing maintenance cost

I started out emulating .NET 9, and the upgrade to .NET 10 wasn't too bad: lots more native code, usage of more interesting Linux syscalls in that native code, etc.
But the upgrade to .NET 11 was seriously nontrivial, not least because of the introduction of [runtime async](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#runtime-async).

I expect subsequent upgrades to be less awful: the direction of travel of the .NET BCL is generally to rewrite native code in C#, which makes it available to PawPrint out of the box, and I'm not aware of any planned massive overhauls comparable to runtime async.

### Runtime async case study

Before .NET 11, a compiler that wanted to produce a `Task` was expected to produce IL which manipulates [`IAsyncStateMachine`](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.compilerservices.iasyncstatemachine?view=net-10.0) structs.
C#'s `async` does this, as does F#'s `task` computation expression (although the original F# `async` is ordinary library code implementing a [trampoline](https://en.wikipedia.org/wiki/Trampoline_(computing))).

As of .NET 11 and the Runtime Async feature, though, compilers can now emit a method body that *looks* almost completely synchronous - including e.g. apparently synchronous calls to [`AsyncHelpers.Await`](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.compilerservices.asynchelpers.await?view=net-10.0).
(The C# compiler can now emit runtime-async code; as far as I can tell, the F# compiler [currently contains](https://github.com/dotnet/fsharp/blob/775aac53dbbfbb6f3a3bc7281696d4bf83e4617b/docs/runtime-async.md) some of the primitives it would need, but they're not yet exposed for easy use.)
The compiler tags the method with the new [`MethodImplOptions.Async`](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.compilerservices.methodimploptions?view=net-11.0) flag, and this informs the JIT that it must compile the method into an async state machine.
It's the *JIT* which converts the apparently-synchronous code into async continuation-passing style.

PawPrint didn't yet formally contain a JIT - it has always contained a [big inline list of code transformations](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint/Intrinsics.fs#L795) PawPrint performs, but that was limited to stubbing out method bodies wholesale.
To support runtime async, the JIT needs to analyse *sequences* of IL instructions, e.g. to recognise the sequence `[call MyMethod ; call
AsyncHelpers.Await]` so as to transform it into an async state machine.
So there was a lot of work to do here.

We are now starting to represent a JIT explicitly.
For example, we have functions which [describe how to call a runtime async method](https://github.com/WoofWare/WoofWare.PawPrint/blob/9bb3d0d10384c380ca5dc23e012f565f4cfde540/WoofWare.PawPrint.Semantics/TaskReturningThunk.fs#L260), and which specifically [identify patterns that the JIT must recognise](https://github.com/WoofWare/WoofWare.PawPrint/blob/9bb3d0d10384c380ca5dc23e012f565f4cfde540/WoofWare.PawPrint.Semantics/AwaitPattern.fs).
To aid static analysis (e.g. trimming branches which can be statically known to be dead), we now [represent some constant folding](https://github.com/WoofWare/WoofWare.PawPrint/blob/9bb3d0d10384c380ca5dc23e012f565f4cfde540/WoofWare.PawPrint.Semantics/JitImport.fs).
This refactor isn't complete: for example, it isn't all plumbed through to the static analysis components yet.

Hopefully future upgrades won't be as hard as "refactor to introduce a JIT"!

## Prior art

Nearly two decades ago, there was [CHESS](https://www.microsoft.com/en-us/research/wp-content/uploads/2016/02/tr-2007-149.pdf).
Later came [Coyote](https://microsoft.github.io/coyote/), but that operates only with certain primitives of the .NET runtime (it controls tasks and locks), whereas PawPrint controls time/IO/randomness etc as well.

Outside .NET, there's [rr](https://github.com/rr-debugger/rr), but I wanted something that was higher level and more knowledgeable about the specific behaviour of the .NET runtime.

The main inspiration for this project is [Antithesis](https://antithesis.com/); I later learned about [Hermit](https://github.com/facebookexperimental/hermit) which feels spiritually similar (though again is lower-level than I would like).

## Future directions

### Static analysis

I've started turning PawPrint's knowledge into a more machine-readable specification of the semantics of the BCL and the runtime.
The first goal in that workstream is: create an analyser which tells you exactly what exceptions can be thrown by any given method.

Ultimately I have in mind something much more powerful: with some kind of symbolic execution, it should be possible to infer purity, and I'd love to see if some kind of malware detector can be built on top.
For example, one could imagine automation which reads every method whose body changed during an upgrade, and symbolically executes it to discover whether it performs IO, to give you a report like: "The NuGet upgrade of LeftPad has introduced a code path which causes a read of the path `/etc/passwd`."

### Formal verification

The thing that makes it really hard to formally verify .NET code is that the BCL and the .NET runtime are *extremely* complicated, poorly specified, somewhat buggy, and built on an architecture which was massively not designed for it.
For example, even if there *aren't* custom exception handlers installed, did you know that almost any exception can run arbitrary user code when you throw it, because the .NET runtime accesses the current culture to format most exceptions, and the current culture is arbitrary user code?
This means even the behaviour of individual IL operations is unbounded and can have arbitrary side effects, because many operations inherently throw.
For example, null dereference causes [NRE](https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception?view=net-11.0) to be raised, which accesses the current culture to format the exception.
Even something so fundamental as an [OOM](https://learn.microsoft.com/en-us/dotnet/api/system.outofmemoryexception?view=net-11.0) will cause an installed [`AppDomain.FirstChanceException`](https://learn.microsoft.com/en-us/dotnet/api/system.appdomain.firstchanceexception?view=net-10.0) handler to run.

An *executable* specification of a .NET runtime, however, would theoretically give a model against which to prove stuff about IL programs.
PawPrint can become such a model.
I'm approaching this by making [certain assumptions explicit](https://github.com/WoofWare/WoofWare.PawPrint/blob/7e04be0e0e6e4c9760a7c92f2d6d9e0aedcff4f3/WoofWare.PawPrint.Analysis/Assumption.fs#L25), though some assumptions are currently implicit because I haven't yet determined where to draw the most ergonomic line.

Anthropic has [teased the use](https://www.anthropic.com/research/formal-verification) of overwhelmingly greater compute and more powerful models to prove things about the semantics of compiled programs against a model of x64 (as foretold by [Mario Carneiro's thesis](https://github.com/digama0/mm0/blob/0d414c0bfdaaeb7fea571895127abc1fa5a3d956/examples/x86.mm0)!).
I'm hoping that even if they release that and it takes off, there will still be room for encoded knowledge about higher-level languages and a machine-executable semantics of higher-level runtimes, and that regardless the machine-readable semantics can be reused in e.g. static analysers in IDEs.

## Give it a go

The packages are [`WoofWare.PawPrint`](https://www.nuget.org/packages/WoofWare.PawPrint) and [`WoofWare.PosixKernel`](https://www.nuget.org/packages/WoofWare.PosixKernel) on NuGet, although given the current incomplete state, if it doesn't work immediately out of the box then I'd probably recommend cloning the repo (`git clone https://github.com/WoofWare/WoofWare.PawPrint`) and taking a source dependency instead, so that an agent can implement anything that's currently missed out.
(The CLAUDE.md file tells Claude to invoke Codex for reviews - this is a project where you probably do want to read the AGENTS/CLAUDE files.)

Raise GitHub Issues for anything you find that is missing, so I can prioritise them!
Feel free also to raise issues for things which you find hard to use, but as I mentioned earlier, the project doesn't at all yet meet my bar for usability, architecture, or docs.

The tests [demonstrate](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/TestFSharpPureCases.fs#L96) how to run an F# program (or a C# program) under PawPrint.

* Run a `dotnet publish` on net10 or net11 for the `linux-x64`, `linux-arm64`, or `osx-arm64` RID. In theory you should be able to run PawPrint on any platform, as long as the artifact under test is one of the supported runtimes; you must target a `PlatformTarget` of `AnyCPU` or you'll get a crash like "... is an image built for one machine...".
* [Locate the .NET runtime](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/TestFSharpPureCases.fs#L103) - consider using [WoofWare.DotnetRuntimeLocator](https://github.com/WoofWare/WoofWare.DotnetRuntimeLocator), [like this](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/FrameworkUnderTest.fs#L240).
* [Expose the bytes of the DLL](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/TestFSharpPureCases.fs#L105) as a stream.
* [Run the program](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.Test/TestFSharpPureCases.fs#L115).

Stop reading here unless you want detailed instructions for how to get started, and to reproduce the examples above: that's the rest of the post.
Happy Christmas!

### Detailed instructions

You can run this highly nontrivial program (unironically! look at all the reflection in `printfn "%A"` and the I/O happening here):

```xml
<!-- HelloFs/HelloFs.fsproj -->
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net10.0</TargetFramework>
    <PlatformTarget>AnyCPU</PlatformTarget>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="Program.fs" />
  </ItemGroup>
</Project>
```

```fsharp
// Program.fs
[<EntryPoint>]
let main argv =
    let squares = [ 1..5 ] |> List.map (fun x -> x * x)
    printfn "Hello from F#! squares = %A, args = %A" squares argv
    List.sum squares % 256
```

Publish it for any runtime which PawPrint can emulate (here I've chosen `linux-x64` because that's the default platform in PawPrint's `KernelConfig.Default`, but you can use `osx-arm64` or `linux-arm64` if you later flip the emulated kernel):

```
$ dotnet publish --configuration Release --framework net10.0 --runtime linux-x64 --self-contained
```

To drive the program, I recommend using [WoofWare.PawPrint.App](https://github.com/WoofWare/WoofWare.PawPrint/blob/2c96aca355f4c283dd1dee71bca71abb95d13e7a/WoofWare.PawPrint.App/Program.fs), but then you have to clone it from GitHub; the invocation would be `dotnet run --project WoofWare.PawPrint.App/WoofWare.PawPrint.App.fsproj -- path/to/HelloFs/bin/Release/net10.0/linux-x64/publish/HelloFs.dll foo bar` from the PawPrint checkout.

Alternatively, you can write your own harness, something like the following:

```xml
<Project Sdk="Microsoft.NET.Sdk">

  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <OutputType>Exe</OutputType>
  </PropertyGroup>

  <ItemGroup>
    <Compile Include="Program.fs"/>
  </ItemGroup>

  <ItemGroup>
    <PackageReference Include="WoofWare.DotnetRuntimeLocator" Version="0.6.1" />
    <PackageReference Include="WoofWare.PawPrint" Version="0.11.519" />
    <PackageReference Include="Microsoft.Extensions.Logging.Console" Version="9.0.2" />
  </ItemGroup>

</Project>
```

```fsharp
open System
open System.Collections.Immutable
open System.IO
open Microsoft.Extensions.Logging
open WoofWare.DotnetRuntimeLocator
open WoofWare.PosixKernel
open WoofWare.PawPrint

[<EntryPoint>]
let main argv =
    let dllPath = argv.[0]
    let args = List.ofArray argv.[1..]
    // If you set this, you can explore different interleavings of execution.
    // The default `None` is a basic round-robin scheduler.
    let pctSeed : uint64 option = None

    let dotnetRuntimes = DotnetRuntime.SelectForDll dllPath |> ImmutableArray.CreateRange
    use fileStream = new FileStream (dllPath, FileMode.Open, FileAccess.Read)
    use hostOut = Console.OpenStandardOutput ()
    use hostErr = Console.OpenStandardError ()

    use loggerFactory =
        LoggerFactory.Create (fun builder ->
            builder.SetMinimumLevel LogLevel.Warning |> ignore<ILoggingBuilder>
            builder.AddConsole (fun options -> options.LogToStandardErrorThreshold <- LogLevel.Trace)
            |> ignore<ILoggingBuilder>
        )

    let logger = loggerFactory.CreateLogger "Program"

    // Get your computer's env vars into the guest's environment.
    // You can just use `KernelConfig.Default` if you don't care.
    let kernelConfig : KernelConfig =
        let entries =
            [
                for entry in Environment.GetEnvironmentVariables () do
                    let entry = entry :?> Collections.DictionaryEntry
                    entry.Key :?> string, entry.Value :?> string
            ]
            |> List.sortWith (fun (left, _) (right, _) -> String.CompareOrdinal (left, right))
            |> List.map (fun (name, value) -> EnvironmentPal.nameValueEntry name value)

        { KernelConfig.Default with
            Environment = entries
        }

    // The guest's `<name>.runtimeconfig.json` feature switches.
    let appContext : AppContextProperties =
        match RuntimeConfig.parse (File.ReadAllBytes (RuntimeConfig.pathForAssembly dllPath)) with
        | Ok properties -> properties
        | Error e -> failwith $"Could not read runtimeconfig.json: %s{e.Message}"

    // How many entries of the guest's output log have reached the host's streams.
    let mutable written = 0

    // Define how the host gets IO out of the guest:
    let writeEntry (role : FileDescriptorRole) (bytes : ImmutableArray<byte>) : unit =
        let destination =
            match role with
            | FileDescriptorRole.StandardOutput -> hostOut
            | FileDescriptorRole.StandardError -> hostErr
            | FileDescriptorRole.StandardInput ->
                failwith "guest OutputLog contains a StandardInput entry (this is an interpreter bug)"

        destination.Write (bytes.AsSpan ())
        destination.Flush ()
        written <- written + 1

    let drainRemaining (state : IlMachineState) : unit =
        let log = state.Kernel.OutputLog

        for i in written .. log.Length - 1 do
            writeEntry log.[i].Role log.[i].Bytes

    let reportDeadlock (during : string) (state : IlMachineState) (stuck : string) : int =
        drainRemaining state
        logger.LogCritical ("Guest deadlocked during {Phase}. Stuck: {StuckThreads}", during, stuck)
        134

    // The exit status a shell would see from the simulated process.
    let onOutcome (outcome : RunOutcome) : int =
        let state = RunOutcome.state outcome
        drainRemaining state

        match outcome with
        | RunOutcome.GuestUnhandledException (state, _thread, exn, _) ->
            logger.LogCritical ("Unhandled exception in guest: {Exception}", UnhandledExceptionReport.describe state exn)
        | _ -> ()

        let numbering = SimulatedUnixPlatform.signalNumbering state.Kernel.UnixPlatform
        ProcessTermination.shellStatus numbering (RunOutcome.termination outcome)

    // Define how the host deals with side-effects performed by the emulated .NET runtime
    // on the POSIX kernel:
    let consume (effect : StepEffect) : unit =
        match effect with
        | StepEffect.WroteToFd (role, bytes) -> writeEntry role bytes
        | StepEffect.NoEffect -> ()

    // Execute the VM
    let rec pump (prepared : Program.PreparedProgram) : int =
        match Program.stepPrepared loggerFactory logger prepared with
        | Program.ProgramStepOutcome.InstructionStepped (prepared, _ranThread, _whatWeDid, effect) ->
            consume effect
            pump prepared
        | Program.ProgramStepOutcome.WorkerTerminated (prepared, _terminatingThread) -> pump prepared
        | Program.ProgramStepOutcome.Completed outcome -> onOutcome outcome
        | Program.ProgramStepOutcome.Deadlocked (prepared, stuck) -> reportDeadlock "execution" prepared.State stuck

    // Execute the VM for a program that hasn't yet started
    let rec pumpStartup (startup : Program.Startup) : int =
        match Program.stepStartup loggerFactory logger startup with
        | Program.StartupStepOutcome.Stepped (startup, _ranThread, _whatWeDid, effect) ->
            consume effect
            pumpStartup startup
        | Program.StartupStepOutcome.WorkerTerminated (startup, _terminatingThread) -> pumpStartup startup
        | Program.StartupStepOutcome.PhaseAdvanced startup -> pumpStartup startup
        | Program.StartupStepOutcome.Completed (Program.ProgramStartResult.Ready prepared) ->
            drainRemaining prepared.State
            pump prepared
        | Program.StartupStepOutcome.Deadlocked (startup, stuck) -> reportDeadlock "startup" startup.State stuck

    Program.beginStartup
        loggerFactory
        (Some dllPath)
        fileStream
        {
            Guest =
                { GuestConfig.Default dotnetRuntimes with
                    Kernel = kernelConfig
                    Argv = args
                    AssemblyPath = Some dllPath
                    AppContext = appContext
                }
            PctSeed = pctSeed
        }
    |> pumpStartup
```

## Appendix: reproducing the examples

The seeds I quote are for WoofWare.PawPrint version 0.11.519, running with `KernelConfig.Default` (in particular, with an empty environment: the harness in the detailed instructions above copies your environment variables into the guest, so you'll need to undo that to reproduce these seeds) except where I say otherwise.
A seed only means anything in the context of a specific compiled program (including the exact versions of FSharp.Core and the .NET runtime, which are part of the guest), so if you want to reproduce them, you need to build the same program as I did.
I used SDK 10.0.403, pinned with a `global.json`:

```json
{
  "sdk": {
    "version": "10.0.403",
    "rollForward": "disable"
  }
}
```

and a project file which pins everything that ends up in the guest, published with `dotnet publish --configuration Release --runtime linux-x64 --self-contained`:

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net10.0</TargetFramework>
    <PlatformTarget>AnyCPU</PlatformTarget>
    <RuntimeFrameworkVersion>10.0.15</RuntimeFrameworkVersion>
    <DisableImplicitFSharpCoreReference>true</DisableImplicitFSharpCoreReference>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="Program.fs" />
  </ItemGroup>
  <ItemGroup>
    <PackageReference Include="FSharp.Core" Version="10.1.403" />
  </ItemGroup>
</Project>
```

Note that the fastest way to sweep for seeds with particular properties is to use [`Program.runToFirstFork`](https://github.com/WoofWare/WoofWare.PawPrint/blob/f6d89c4b66025ddaa096669b8abbf9f7d9557422/WoofWare.PawPrint/Program.fs#L501) to reuse the prefix of execution before there are any scheduling decisions to make; that's how I got these seeds.

