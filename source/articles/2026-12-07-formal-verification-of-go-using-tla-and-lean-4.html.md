---
title: Formal verification of Go using TLA+ and Lean 4
date: 2026-12-07 23:00 UTC
tags: go, formal-methods, tla, lean, ai, oped
published: true
---
**TL;DR**

- **Cheap to try.** The agent writes the models, the contracts and the proofs. You read the results.
- **Finds real bugs.** Five in Kit: four from TLA+ and one from Lean 4. The existing tests found none of them.

Over two days I built a Go to Lean 4 translator, wrote TLA+ models of a real Go program, and found five real bugs in it. All five are fixed.

The program is [Kit](https://github.com/kitproj/kit), my workflow engine for local development. I started it in December 2022, and for almost three years I wrote it by hand: hundreds of commits with no AI in them. Today agents write every change to it. GitHub Copilot opens pull requests, and agents wrote all the code in this post, including the translator, [go2lean](https://github.com/kitproj/go2lean). I wrote go2lean's project plan at 5pm on 6 December. By 5pm the next day it was at v0.4.0 and running in Kit's CI.

That's why I did this. When an agent writes the code, I need a better way to check it than reading every line. I wanted to know if TLA+ and Lean could give me that check on real code. The five bugs say they can.

For each bug, this post shows the code, what found it, how, and the fix. Then it covers what this means for review, and how to set up both tools on your own code.

## The scheduler {#scheduler}

Four of the five bugs are in Kit's scheduler, about 550 lines of Go in `internal/run.go`. Its design is a common one.

A main loop reads task names from a channel. For each one, it checks that the parents are done, cancels the old run of that task, and starts a goroutine for the new run. The goroutine takes a per-task mutex, runs the process, sets the phase (`running`, `succeeded`, `failed`), and sends the children's names back to the main loop. A timer per task marks it `stalled` if it prints nothing for 30 seconds. A second channel carries status changes to the web UI.

That's five kinds of goroutine sharing two bounded channels, a mutex per task and a phase per task. `go test -race` was clean, which tells you there are no unsynchronised memory accesses. It tells you nothing about the order things happen in.

## Bug 1: a job can run twice {#double-run}

**Found by:** TLA+, in 5 seconds. **Fixed in:** [kitproj/kit#135](https://github.com/kitproj/kit/pull/135).

Take the smallest interesting workflow: jobs `A` and `B`, and job `C` that depends on both. When a job succeeds, it queues each of its children. The goroutine for a run stored its own cancel function once it started:

~~~go
// queueChildren, in the goroutine of a parent that succeeded
events <- child

// the main loop, for each task name it reads
node.doCancel()
go func(node *TaskNode) {
    node.mu.Lock()
    ctx, cancel := context.WithCancel(ctx)
    defer cancel()
    node.setCancel(cancel)
    ...
}(node)
~~~

`A` and `B` both succeed, and each sends `C`. The main loop starts a goroutine for the first `C`. The second `C` arrives before that goroutine calls `setCancel`, so `doCancel` calls the old cancel function, which belongs to no run at all. It stops nothing, and the main loop starts a second goroutine. The mutex stops the two runs overlapping, but both run `C` to completion, one after the other.

**How TLA+ found it.** The model has one variable for each thing the Go code shares: the phase of each task, the contents of the `events` channel, which goroutine holds each mutex, and which goroutine's cancel function is stored on each task. Each Go statement that touches shared state is one step. Here's the goroutine storing its cancel function:

~~~tla
\/ /\ pc[g] = "reg"
   /\ cancelReg' = [cancelReg EXCEPT ![t] = g]
   /\ Goto(g, "w1")
~~~

The property is one line: no job succeeds twice, because this workflow has no restarts or file watchers. TLC, the model checker, visits every reachable state. It doesn't sample interleavings the way a test does. It tries all of them, and after 352,385 states it found one where `C` succeeded twice, with the trace that got there.

**The fix.** The obvious fix is to store the cancel function before starting the goroutine. I'd have stopped there. The model showed it isn't enough, because the first run can finish before the second event is read. So the fix does both. Children get their own event type, and the main loop ignores a child event when no parent has succeeded again since the child last started:

~~~go
// fresh tells if a child event for task must start a run: the task did not
// run yet, or a parent let it start again after the last run.
func (d dispatches) fresh(task string, parentGens map[string]int) bool {
    seen, ok := d[task]
    if !ok {
        return true
    }
    for parent, gen := range parentGens {
        if gen > seen[parent] {
            return true
        }
    }
    return false
}
~~~

I tried to write an end-to-end test for this one, with eight parents and twenty iterations. It passed every time on the broken code. The main loop takes microseconds per event and the parents finish milliseconds apart, so the window is real but tiny. That test would have given me false confidence, so I deleted it and unit tested `fresh` instead.

## Bug 2: Kit hangs after a stall {#stall}

**Found by:** TLA+, in 2 minutes 25 seconds. **Fixed in:** [kitproj/kit#135](https://github.com/kitproj/kit/pull/135).

The stall timer did this:

~~~go
stallTimers[name] = time.AfterFunc(stalledTime, func() {
    if phase := taskNode.getPhase(); phase == "starting" || phase == "running" {
        taskNode.setStatus("stalled", fmt.Sprintf("no output for %s or more while %s", stalledTime, phase))
        ...
    }
})
~~~

`getPhase` and `setStatus` each take the lock, but the check and the set are two separate steps. In between, the job can finish.

**How TLA+ found it.** The model has no time. Any timer can fire at any moment, and any process can exit at any moment. That sounds unrealistic, but it means the model covers every timing, including the unlucky ones. TLC found this interleaving. The timer reads `running`. The job sets `succeeded` and queues its children. Then the timer sets `stalled`. The child sees a stalled parent, decides it's blocked, and drops the event. Every goroutine finishes, the channel is empty, and Kit sits there forever. TLC reports that as a deadlock, which in TLA+ means a state where nothing can happen and the program hasn't exited.

To hit this for real you need a job that's silent for 30 seconds and exits at the moment the timer fires. Rare, but a user who hit it would never work out why.

**The fix.** Read and write the phase in one step, under the lock:

~~~go
func (n *TaskNode) markStalled(timeout time.Duration) (string, bool) {
    n.status.Lock()
    defer n.status.Unlock()
    if n.Phase != "starting" && n.Phase != "running" {
        return "", false
    }
    n.Message = fmt.Sprintf("no output for %s or more while %s", timeout, n.Phase)
    n.Phase = "stalled"
    return n.Message, true
}
~~~

The test is a unit test of `markStalled`. An end-to-end test would need a 30-second silence that ends at an exact moment.

## Bug 3: with `-p 0`, every task blocks {#no-ui}

**Found by:** TLA+, in under a second. **Fixed in:** [kitproj/kit#135](https://github.com/kitproj/kit/pull/135).

~~~go
statusEvents := make(chan *TaskNode, 100)
if port > 0 {
    go StartServer(ctx, port, wg, subgraph, statusEvents)
}
...
statusEvents <- node
~~~

This one is simple once you see it, and I didn't. Only the web UI reads `statusEvents`. `-p 0` turns the UI off, so nothing reads it. The channel holds 100 items, and each run makes about three status changes. After that, every send blocks, while it holds the task's mutex. A long session with file watching hangs after about 33 rebuilds. Every existing test used `-p 0`, and every one finished well under 100 changes.

**How TLA+ found it.** The UI is a constant in the model. With `UI = FALSE`, nothing takes from the channel, and TLC found the deadlock in 2,141 states.

**The fix.** Only send when there's something to read:

~~~go
sendStatus := func(node *TaskNode) {
    if port > 0 {
        statusEvents <- node
    }
}
~~~

This one was easy to test end to end: 60 jobs and a 20-second timeout. It fails on the old code and passes on the new.

## Bug 4: a bad container port is ignored {#port}

**Found by:** Lean 4, with go2lean. **Fixed in:** [kitproj/kit#137](https://github.com/kitproj/kit/pull/137).

TLA+ is good at concurrency and indifferent to what the code does with a string. For that there's Lean. `Port.Unstring` parses `"8080"` or `"8080:80"` from `tasks.yaml`:

~~~go
func (p *Port) Unstring(s string) error {
    parts := strings.Split(s, ":")
    containerPort, err := strconv.ParseUint(parts[0], 10, 16)
    p.ContainerPort = uint16(containerPort)
    switch len(parts) {
    case 1:
        p.HostPort = p.ContainerPort
        return err
    case 2:
        hostPort, err := strconv.ParseUint(parts[1], 10, 16)
        p.HostPort = uint16(hostPort)
        return err
    ...
~~~

**How Lean found it.** With go2lean you write the contract as a comment and the file stays valid Go. This contract is one line: if there's no error, there was a container port. It's written on a copy of the function, for a reason I'll come to.

~~~go
//lean:ensures result == nil ==> len(parts[0]) > 0
~~~

Lean couldn't prove it, and the goal it got stuck on was the bug:

~~~
h✝ : ↑parts.data.size = 2
a✝¹ : b✝¹ = none → 0 < ↑parts.data[Int.toNat 0]!.data.size
a✝ : b✝ = none → 0 < ↑parts.data[Int.toNat 1]!.data.size
⊢ b✝ = none → 0 < ↑parts.data[Int.toNat 0]!.data.size
~~~

With two parts, the function returns `b✝`, the error from the *second* parse. Lean knows the first error, `b✝¹`, says something about `parts[0]`, but nothing connects it to the return value. The `:=` in `case 2` declares a new `err` and hides the first one. So `":8080"` parses with no error and a container port of 0, and `"70000:80"` gives 65535.

go2lean doesn't translate `strings` or `strconv` yet, so I proved a copy of the function with the two library calls swapped out: the split became a parameter, and `ParseUint` became a byte loop with the same errors. The control flow, including the `:=`, is identical. A Go test on the real function confirmed the bug.

**The fix.** Three lines:

~~~go
case 2:
    if err != nil {
        return err
    }
    hostPort, err := strconv.ParseUint(parts[1], 10, 16)
~~~

With it, Lean checks all 11 theorems, with no `sorry` and no extra axioms.

## Bug 5: Kit kills the hook of the last task {#hooks}

**Found by:** TLA+, in under a second. **Fixed in:** [kitproj/kit#116](https://github.com/kitproj/kit/pull/116).

Kit has a pull request that adds lifecycle hooks: a task to run when a task or the whole workflow succeeds or fails. GitHub Copilot wrote it in March and reworked it in June, after review comments. Before merging it, I asked for a second model, `KitHooks.tla`, of the same diamond workflow with hooks, where the user can press Ctrl-C at any moment.

~~~go
setNodeStatus(node, "succeeded", "")
runLifecycleHook(ctx, t.GetOnSuccess(), wf, out, logger)
~~~

A task sets its final status, then runs its hook in the run's context. Setting the status tells the main loop. If that task was the last one you asked for, or it failed with `restartPolicy: Never`, the main loop starts to shut down and cancels the root context. The hook's context is a child of it, so the shutdown kills the hook, usually just after it starts. The one hook you'd most want to run, for the task that finished the job, is the one most likely to die.

**How TLA+ found it.** The property says that only the person can stop a hook:

~~~tla
HookNotKilled == ~interrupted => killed = {}
~~~

TLC found a state where a hook was killed and nobody had pressed Ctrl-C, after 845 states.

**The fix.** Each hook gets its own context, which only a signal can cancel. The workflow hooks already did this. Kit still waits for the hook to finish before it exits.

~~~go
func runLifecycleHook(taskName string, wf *types.Workflow, out io.Writer, logger *log.Logger) {
    ...
    ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
    defer stop()
~~~

Two new Go tests fail on the old code, one with `context canceled` and one with `signal: killed`. TLC also showed something that isn't a bug, but that I didn't know: `C` can start while `B`'s success hook is still running. Hooks are for side effects like notifications, so I kept that behaviour and wrote it down.

The hooks model, the fix and the tests took an agent five minutes, and they found a bug that review had missed.

Writing the tests for all this turned up one more bug, which had nothing to do with either tool. Kit called `Getpgid` on each new process, and on macOS that fails if the process has already exited. A task as quick as `true` failed now and again with "no such process".

## From reviewing code to reviewing evidence {#evidence}

For most of my career, "is this change right?" meant reading the code. That worked when people wrote the code at the speed people write. It doesn't work when an agent writes it. Agents write more code than I can read, and reading was never a strong check anyway. Bug 5 was in a pull request that had been through review, and every test passed. A reviewer reads the interleavings they think of, the same as the author.

So I review something else now: the evidence. A TLC trace is evidence that a bug exists, step by step, and I can check every step against the Go. A clean TLC run over 5 million states is evidence that the fix works for every interleaving in the model. A Lean proof is stronger still: Lean's kernel has checked that the contract holds for every input. I don't have to trust the agent that wrote the code, or the agent that wrote the proof. I have to trust the checker.

What I still read is much smaller. The contract on `Port.Unstring` is one line. The scheduler model is about 340 lines for 550 lines of Go, and it's written to be read. The question I ask changes too. I used to ask "is this code right?" Now I ask "is this the right property?" Should a hook survive Kit shutting down? Can a job ever succeed twice? Those are questions about what I want, and I'm the right person to answer them. Whether 550 lines of concurrent Go do what I want is a question a model checker answers better than I do.

The evidence has limits, and I need to know them. A model leaves things out: Kit's has no services, probes or file watchers yet. I proved a copy of `Port.Unstring`, not the function itself. A proof is only as good as its contract, and a model is only as good as its match to the code. Reviewing the evidence means knowing what's missing from it as well. But it's a much smaller job than reading every line, and a much stronger check.

Trust the agent to write the code. Verify what it wrote with tools that don't get tired.

## Setting up TLA+ {#tla-setup}

TLA+ describes a system as a set of variables and the steps that can change them. You don't need to install much to try it. TLC is one jar, `tla2tools.jar` from the [TLA+ releases](https://github.com/tlaplus/tlaplus/releases), and it needs Java 11 or later.

Most of a model like Kit's is a mechanical transcription of the Go. The hard part is choosing what to leave out. The model I'd start from has:

- one variable for each piece of shared state: each channel, each mutex, each phase, each stored cancel function
- one step for each Go statement that touches shared state, with a program counter per goroutine
- the smallest workflow that's interesting, here two parents and a child
- no time: timers fire and processes exit whenever they like
- invariants for what must never happen, and TLC's deadlock check for hangs

Each fix is a constant in the model, and each config file turns some on. This is `Fixed.cfg`:

~~~
CONSTANTS
  UI = TRUE
  StatusCap = 3
  StallTimer = TRUE
  MaxG = 4
  FixStall = TRUE
  FixDedupe = TRUE
SPECIFICATION Spec
INVARIANTS TypeOK NoConcurrentRun NoDoubleRun NoOverflow
CHECK_DEADLOCK TRUE
~~~

`StatusCap` is 3, not 100. A small channel shows the same behaviours with far fewer states.

So the same model checks the broken code and the fixed code. That gives you a regression test for the model itself. Kit's `tla/check.sh` checks that the fixed configs find no error and that each broken config still finds its bug. If someone edits the model and the bugs stop showing up, the model has stopped being a test.

~~~sh
check DoubleRun "Invariant NoDoubleRun is violated"
check StallHang "Deadlock reached"
check NoUIHang  "Deadlock reached"
check Fixed     "Model checking completed. No error has been found."
~~~

You don't need Java on your laptop. `tla/run.sh` runs TLC in a container when there's no `java` on the path:

~~~sh
docker run --rm -v "$PWD":/spec:ro -v "$HOME/.cache/tla-tools":/tools:ro -w /tmp \
  eclipse-temurin:21-jre java -XX:+UseParallelGC -cp /tools/tla2tools.jar \
  tlc2.TLC -workers auto -metadir /tmp/states -noGenerateSpecTE \
  -config "/spec/$c.cfg" "/spec/$spec.tla"
~~~

In CI, a GitHub workflow sets up Java, downloads the jar and runs `tla/check.sh` whenever `tla/` changes. It takes about 4 minutes on a free runner.

## Setting up go2lean {#lean-setup}

go2lean translates Go into Lean 4, so you can prove that a Go function does what its contract says. You write contracts as `//lean:` comments, so the code stays plain Go. You need Go and [elan](https://github.com/leanprover/elan), the Lean version manager (`brew install elan-init` on a Mac). Add go2lean as a tool of your module, so `go.mod` records its version:

~~~sh
go get -tool github.com/kitproj/go2lean/cmd/go2lean@latest
go tool go2lean init
go tool go2lean check ./...
~~~

`init` makes a Lean project in `lean/`. Then write a contract on a function. These are the ones on Kit's `Port.GetHostPort`:

~~~go
//lean:ensures p.HostPort != 0 ==> result == p.HostPort
//lean:ensures p.HostPort == 0 ==> result == p.ContainerPort
//lean:ensures p.ContainerPort != 0 ==> result != 0
func (p Port) GetHostPort() uint16 {
    if p.HostPort == 0 {
        return p.ContainerPort
    }
    return p.HostPort
}
~~~

`check` writes the Lean model of the package and a proof stub for each function, then builds them. For simple functions the stub proves the contract with no change. Each function also gets a proof that it doesn't panic, so no division by zero and no overflow. When a proof fails, `check` names the Go function and its line, and Lean shows you the goal it couldn't prove. That goal is where you look for the bug.

Kit's CI runs `go tool go2lean gen` and fails if the generated Lean is out of date, so the models can't drift from the Go. Start with the [tutorial](https://github.com/kitproj/go2lean/blob/main/docs/tutorial.md). go2lean is two days old, so it has limits. It doesn't translate `strings` or `strconv` yet, which is why I proved a copy of `Port.Unstring`. Using it on Kit also found a bug in go2lean itself: with a `return` inside a loop, a local variable called `v` clashed with a name the translator generates.

## Try it yourself {#prompts}

You don't need to write the model or the contracts by hand. These are the two prompts I'd give a coding agent to set this up on another Go project. Run them one at a time, and read the traces and the contracts it comes back with.

**TLA+**

~~~
Set up TLA+ model checking for this Go project.
- Find the concurrent code (goroutines, locks, channels, timers) and model it in tla/<Name>.tla.
- Make one TLC config for each bug you expect to find, and one config with the fixes on, which must pass.
- Add tla/check.sh. It fails if the fixed config finds an error, or if a bug config stops finding its bug.
- Add tla/run.sh. If there is no local Java, it runs TLC in a temporary container. Do not install Java.
- Fix each bug in the Go code and add a Go test for it.
- Write tla/README.md: what the model covers, what it leaves out, the configs and their results.
- In .gitattributes, add `tla/*.cfg linguist-language=TLA`.
- CI: a workflow that runs check.sh on push and PR to main. Run it only when tla/**, the workflow file, or the Go files the model covers change. Skip it for docs, *.md and dependency bumps.
~~~

**go2lean**

~~~
Set up go2lean for this Go project. Read the README at github.com/kitproj/go2lean.
- Put go2lean in go.mod as a tool.
- Give the pure logic (parsing, state choices, getters) contracts. Prove them in place, or move them to internal/verified/<pkg>.
- Run `go tool go2lean gen` and `go tool go2lean check` until the proofs pass with no `sorry` and no unchecked axioms.
- Fix any bug a contract finds, and add a Go test for it.
- CI: one job checks that the generated Lean is up to date. A second job installs elan and runs `go2lean check`. Run both only when *.go, go.mod, go.sum, lean/** or the workflow file change. Skip them for docs, *.md and non-Go changes.
~~~

## A cheap way to verify {#cost}

The bugs weren't exotic. An event that arrives twice, a check-then-act race, a channel nobody reads, a shadowed `err`, a context that dies too early. Every Go developer has written all five. They survived because tests only see the interleavings and inputs their author thought of.

It was a cheap way to find them. Two days, including building go2lean from nothing. The first TLA+ model took about an hour from my first question to a pull request with fixes. The hooks model took five minutes. TLC checks all the models in a few minutes on a free CI runner, every time the model changes. With an agent writing the models, my job was to read the traces, and a trace that names the exact step where it goes wrong is a lot more convincing than "this looks racy".

The two tools split the work well. TLA+ for the protocol: who talks to whom, in what order, through which channel. Lean for the function: what this piece of code does with its input. If you have Go with goroutines and channels in it, model the coordination first. That's where four of my five bugs were. And model a feature before you merge it, not after.

Kit went from every line written by me to every line written by an agent. The way I check it has to change with it. For me, that's TLA+ and Lean, run by the agents, with the evidence in front of me.
