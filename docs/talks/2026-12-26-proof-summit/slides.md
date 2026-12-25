---
marp: true
theme: takibi
paginate: true
footer: "Proof Summit 2026, 2026-12-26"
---

<style>
h1 { line-height: 1.2; letter-spacing: 0; }
section.lead h1 { font-size: 1.9em; line-height: 1.25; max-width: 1000px; }
section.statement h1 { font-size: 1.95em; line-height: 1.4; }
.tag { border-radius: 8px; color: white; display: inline-block; font-size: 20px; font-weight: 700; padding: 2px 14px; }
.re { background: #c9360d; }
.mi { background: #2b6a4d; }
.flow { align-items: stretch; display: flex; gap: 10px; margin: 0.7em 0; }
.box { background: white; border: 2px solid #d9c7ae; border-radius: 12px; flex: 1; font-size: 23px; line-height: 1.4; padding: 14px 16px; text-align: center; }
.box b { display: block; font-size: 26px; }
.arrow { align-self: center; color: var(--takibi-flame); flex: none; font-size: 34px; font-weight: 700; }
.hot { background: #ffe6dc; border-color: var(--takibi-flame); }
.good { background: #e3f3e8; border-color: #2b6a4d; }
.dark { background: var(--takibi-night); border-color: var(--takibi-night); color: white; }
.seq { font-size: 25px; }
.seq td:first-child { color: var(--takibi-muted); text-align: center; width: 2em; }
.src { color: var(--takibi-muted); font-size: 18px; }
section.invert .src { color: #c8cce0; }
section.invert td strong { color: #c9360d; }
section.invert pre code { background: transparent; color: inherit; }
table { display: table; font-size: 0.86em; }
section.dense table { font-size: 0.74em; }
section.dense td:first-child { white-space: nowrap; }
pre .hljs-name { color: #ff8a5b; }
header { color: var(--takibi-muted); font-size: 15px; left: 76px; top: 26px; }
header strong { color: #c9360d; }
section.invert header { color: #c8cce0; }
section.invert header strong { color: #ffc16c; }
section.gen h1 { margin-bottom: 0.4em; }
section.gen p { font-size: 24px; margin: 0.35em 0; }
section.gen pre { font-size: 17.5px; margin: 0.3em 0; }
.cols { display: flex; gap: 20px; }
.cols > div { flex: 1; min-width: 0; }
section.agenda ol { font-size: 34px; line-height: 1.55; list-style: none; padding-left: 0; }
section.agenda li { color: #8089ad; padding: 2px 18px; }
section.agenda li.now { background: rgba(255, 193, 108, 0.14); border-left: 8px solid var(--takibi-ember); color: white; font-weight: 700; }
section.agenda li small { font-size: 0.68em; font-weight: 400; margin-left: 0.8em; }
</style>

<!-- _class: lead -->
<!-- _paginate: false -->
<!-- _footer: "" -->

# Formal methods in practice for OS kernel development

## Detecting defects with Z3, TLA+ and herdtools7

Kiwamu Okabe
kiwamu@metasepi.org
https://metasepi.org/

<!--
Time: 25 s (total 0:25)
Today I will talk about how we use formal methods to develop an OS kernel. Three tools appear, but the main character is the defect, not the tool.
-->

---

<!-- _class: invert agenda -->
<!-- header: "**Intro** | Z3 | TLA+ | herd7 | Summary" -->
<!-- _header: "" -->

# Agenda

<ol>
<li class="now">1. Intro<small>Why start from defects?</small></li>
<li>2. Z3<small>Cases about values</small></li>
<li>3. TLA+<small>Cases about the order of steps</small></li>
<li>4. herd7<small>Cases about memory ordering</small></li>
<li>5. Summary<small>Which tool when, and staying in sync</small></li>
</ol>

<!--
Time: 20 s (total 0:45)
The talk has five parts. First, why we start from defects. Then cases for each of the three tools, in order.
-->

---

# Takibi: building an OS and its language together

<div class="flow">
<div class="box"><b>Takibi language</b>Compiler written in OCaml<br>Refinement types<br>Linear types, effects</div>
<div class="arrow">&harr;</div>
<div class="box"><b>Takibi kernel</b>Linux-compatible, multicore<br>Runs on QEMU and Raspberry Pi 5</div>
</div>

Goal: turn the kernel's **runtime errors into compile errors**

- Not a deep proof of a few parts, but a light touch across the whole kernel
- As a rule, no heavy annotations and no hand-written proofs

<!--
Time: 40 s (total 1:25)
Takibi is a compiler written in OCaml, and a Linux-compatible kernel written in that language. We build both, so we can change either.
The goal is to turn runtime errors into compile errors. We do not aim to fully prove functional correctness. The policy is to remove whole classes of defects by cheap means.
-->

---

# We cannot know in advance where defects hide

![w:1040](assets/defect-distribution.png)

Verification effort is limited. **Spread evenly, it may miss where defects cluster**

<!--
Time: 30 s (total 1:55)
Investing in quality is like betting at roulette. The chips are limited, so we want to put them where they are likely to win. But in a product still being built, we do not know where the defects gather.
In the figure, Test is a test and Defect is a defect.
-->

---

# So bet on the square that already came up

> Leave the root cause alone, and the same kind of defect is likely to return

<div class="flow">
<div class="box hot"><b>A defect appears</b>Now we know one spot</div>
<div class="arrow">&rarr;</div>
<div class="box"><b>Root cause</b>Why did it happen?<br>Why did we miss it?</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Prevent recurrence</b>Stop the whole<br>class at once</div>
</div>

**Thorough recurrence prevention naturally focuses the effort where it matters**

<!--
Time: 35 s (total 2:30)
So we bet on the square where a defect has already appeared. We lock the stable door after the horse has bolted, on purpose: that is recurrence prevention.
The important part is not to stop at the fix. We also ask why the tests missed it, and whether we can prevent the whole class. This is a hypothesis, but Takibi applies it thoroughly.
-->

---

# The reverse of "we tried a formal method"

<div class="flow">
<div class="box"><b>Pick a formal method</b></div>
<div class="arrow">&rarr;</div>
<div class="box"><b>Look for a target</b></div>
<div class="arrow">&rarr;</div>
<div class="box"><b>Found a bug</b></div>
</div>

<div class="flow">
<div class="box hot"><b>A defect appears</b></div>
<div class="arrow">&rarr;</div>
<div class="box"><b>Identify its class</b></div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Pick a method that prevents it</b></div>
</div>

Today's cases follow **the lower order**

<span class="tag re">Reactive</span> after a real defect &emsp; <span class="tag mi">Proactive</span> closing a visible hole first

<!--
Time: 35 s (total 3:05)
Case studies of formal methods often go like this: pick a method, apply it, and find a bug.
Today is the reverse. The defect comes first, and we choose a method to prevent it. The slides carry tags. Red is recurrence prevention after a real defect. Green is proactive prevention of a defect that has not happened yet.
-->

---

# Prevention goes into both OS and language

<div class="flow">
<div class="box hot"><b>Kernel defect</b></div>
<div class="arrow">&rarr;</div>
<div class="box"><b>Fix the kernel</b>Design, locks, tests</div>
</div>
<div class="flow">
<div class="box hot"><b>Kernel defect</b></div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Fix the language</b>Make the same mistake a compile error</div>
</div>

Usually, it is hard to push a countermeasure back into the compiler or the kernel

**If we build both, how far can we prevent recurrence? That is the Takibi experiment**

<!--
Time: 35 s (total 3:40)
In ordinary product development, even when the cause is in Linux or GCC, it is hard to go as far as putting a countermeasure there.
Takibi builds both, so a kernel defect can become a language improvement. Later I will show a model checking counterexample that became a compile error.
-->

---

# Choose the cheapest countermeasure first

| Priority | Countermeasure | Defects it suits |
| --- | --- | --- |
| 1 | **Types** | The code itself shows the mistake |
| 2 | **Model checking** | Caused by the order of several steps (a machine tries every possible order) |
| 3 | **Build-time checks** | Found by mechanically checking build outputs or mapping tables |

- Whatever we choose, we confirm that it **detects the original defect**
- We write tests too, but consider the options above before settling for a test alone

<!--
Time: 30 s (total 4:10)
Countermeasures have priorities. Types come first, because they are inferred, or written once in a function signature and effective at every call. Protocols that types cannot express go to model checking. Next come build-time checks.
Whichever we choose, we put the original defect back and confirm that it is detected.
-->

---

# Today's three tools look at different layers

<div class="flow">
<div class="box"><b>Z3</b><br><strong>Values</strong><br><br>Does the result of this<br>expression stay in range?</div>
<div class="box"><b>TLA+ / TLC</b><br><strong>State transitions</strong><br><br>Does anything break<br>if steps run in this order?</div>
<div class="box"><b>herdtools7</b><br><strong>Memory ordering</strong><br><br>May the CPU show this<br>result to another core?</div>
</div>

Checking one layer **does not reveal defects in another**

<!--
Time: 35 s (total 4:45)
Here are today's three tools. Z3 is an SMT solver and examines expressions over values. TLA+ is a language for specifying state transitions, and its model checker TLC explores the order of steps. herd7, part of herdtools7, examines the results that a CPU memory model allows.
They look at different layers, so none replaces another.
-->

---

<!-- _class: invert agenda -->
<!-- header: "Intro | **Z3** | TLA+ | herd7 | Summary" -->
<!-- _header: "" -->

# Z3 cases

<ol>
<li>1. Intro<small>Why start from defects?</small></li>
<li class="now">2. Z3<small>Cases about values</small></li>
<li>3. TLA+<small>Cases about the order of steps</small></li>
<li>4. herd7<small>Cases about memory ordering</small></li>
<li>5. Summary<small>Which tool when, and staying in sync</small></li>
</ol>

<!--
Time: 8 s (total 4:53)
Now the Z3 cases.
-->

---

<!-- _class: invert -->

# <span class="tag re">Reactive</span> Incident: a bad access judged "safe"

```takibi
let mut words: [u32; 80];

fn h(a: {0..<100 as usize}, b: {20..<61 as usize}) {
    let c: usize = max(a - b, 0);
    words[c] = 0;          // compiler: "c is 0..<80, so this is safe"
}
```

With `a = 0, b = 60`, the `usize` subtraction wraps around

- What the compiler computed: `max(-60, 0) = 0`
- What the machine computes: `18446744073709551556`

**A defect in the type checker itself** <span class="src">(#935)</span>

<!--
Time: 40 s (total 5:33)
The first incident is in the compiler, not the kernel. Takibi can write the range of a value in its type. If the value is known to be in range, the runtime bounds check is omitted.
The compiler judged this code safe. But usize is unsigned, so 0 minus 60 does not become negative. It wraps to a huge number. The type checker, which exists for safety, was letting an out-of-bounds access through.
-->

---

# What is Z3? It finds values that fit conditions

An **SMT solver**: give it conditions as formulas, and it automatically answers whether any values satisfy them

| Conditions | Z3's answer | Meaning |
| --- | --- | --- |
| `x + y = 10` and `x - y = 4` | `sat` (x = 7, y = 3) | Such values exist |
| `x > 5` and `x < 3` | `unsat` | **No** such values exist |

To hunt for defects, pass **what must not happen** as the condition

- `sat` &rarr; we get **concrete values** that trigger the defect
- `unsat` &rarr; it cannot happen under those conditions

Official site: https://github.com/Z3Prover/z3

<!--
Time: 40 s (total 6:13)
Let me introduce Z3. Z3 is a tool called an SMT solver. Give it conditions, like simultaneous equations, and it automatically answers whether some values satisfy them. If so, it says sat and gives concrete values. If not, it says unsat.
To hunt for defects, we make the condition something that must not happen. If the answer is sat, those values reproduce the defect.
-->

---

# Ask Z3, and it returns a counterexample

Given <code>0 &le; a &lt; 100</code>, <code>20 &le; b &lt; 61</code> and `c = max(a - b, 0)`,
**do any a and b exist such that <code>c &ge; 80</code>?** The same question in Z3's notation:

```lisp
(assert (bvult a (_ bv100 64)))
(assert (bvuge b (_ bv20 64)))
(assert (bvult b (_ bv61 64)))
(define-fun d () (_ BitVec 64) (bvsub a b))
(define-fun c () (_ BitVec 64) (ite (bvugt d (_ bv0 64)) d (_ bv0 64)))
(assert (bvuge c (_ bv80 64)))        ; the result that must not happen
(check-sat)
```

```text
sat    a = 34, b = 42, c = 18446744073709551608
```

It uses **the same arithmetic as a 64-bit machine**, so it sees the wraparound

<!--
Time: 40 s (total 6:53)
Let us ask Z3 the same thing. The sentence at the top and the Z3 formulas below mean the same, so do not worry about how to read the formulas. Do any a and b exist that make c 80 or more? The answer is sat: they exist, and we get concrete values.
The point is to use bit vectors. They are not mathematical integers. They compute exactly as a 64-bit machine does, so the wraparound is visible. The declarations are omitted here.
-->

---

# Why did we miss it?

**A compiler test had pinned the wrong behavior as "correct"**

| | What the test said | |
| --- | --- | --- |
| Jul 5 | With `i32`, `max(a - b, 0)` needs no bounds check | Correct |
| Jul 7 | Only the type changed to `usize`. **Expected result unchanged** | **Wrong** |
| Oct 23 | A review found the defect | |

With `i32`, the subtraction goes negative and `max` makes it 0. With `usize`, it wraps

> What we need is not one more test, but **an independent judge**

<!--
Time: 45 s (total 7:38)
Why did the tests not find it? In fact, we had a compiler test confirming that this pattern needs no bounds check.
It was first written with the signed type i32, and was correct. Two days later, when array indices were unified to usize, only the type was rewritten and the expected result was left as it was. For three and a half months from then, the test protected the mistake.
Expected values written by people can be wrong too. That is why we need an independent judge.
-->

---

# Prevention: give the compiler a second referee

<div class="flow">
<div class="box"><b>Compiler</b>Infers value ranges and<br>judges safety</div>
<div class="arrow">&rarr;</div>
<div class="box"><b>SMT-LIB</b>Writes out each conclusion<br>with its premises</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Z3</b>Looks for a counterexample</div>
</div>

- **The compiler still makes the decision**. Z3 only re-checks the conclusion
- Z3 never rescues code that the compiler rejected
- `sat`, `unknown` and a timeout all fail the build

<span class="src">#952: filed the day #935 was found, completed the next day</span>

<!--
Time: 40 s (total 8:18)
As the countermeasure, we write every range decision of the compiler out as SMT-LIB and have Z3 re-check it.
We did not hand type checking over to Z3. The compiler decides, and Z3 only looks for mistakes. So whether code compiles never depends on Z3's mood. An answer of "I don't know" is also a failure.
-->

---

# On its first day, it found the next defect

```text
0xFFFFFFFFFFFFFFFF / 64
```

| | Result |
| --- | --- |
| Compiler's judgment | `0` |
| Actual value | `288230376151711743` |

**Why 0?** The compiler computed constants with its own **signed integers**

`0xFFFF...FFFF` &rarr; read as `-1` &rarr; `-1 / 64` truncates toward zero to `0`

> Preventing a subtraction defect revealed **a division defect** <span class="src">(#956)</span>

<!--
Time: 45 s (total 9:03)
On the first day the mechanism ran, it found another defect. The compiler is written in OCaml, and used OCaml's signed integers to compute constants. A value with all bits set is minus 1 when signed. Divide it by 64, truncate toward zero, and you get 0.
Believing the result was always 0, the compiler had also removed a bounds check that was needed. The countermeasure for subtraction found a defect in division.
-->

---

# <span class="tag re">Reactive</span> We misinformed the referee

<div class="flow">
<div class="box hot"><b>First version</b>Pass Z3 the <code>0</code><br>computed by the compiler<br><br>Z3: "<code>0</code> is safe. <code>unsat</code>"</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>After the fix</b>Pass Z3 the original<br><code>0xFFFFFFFFFFFFFFFF / 64</code><br><br>Z3: "<code>sat</code>"</div>
</div>

**If both checks share the same mistake, checking twice finds nothing** <span class="src">(#960)</span>

- Pass **the source expression**, not the compiler's computed result
- We still trust that the conditions are written out correctly

<!--
Time: 40 s (total 9:43)
But the referee's side had a hole too. For some conditions, the compiler was passing Z3 a constant it had already computed. Hand over a wrong 0, and Z3 correctly answers that 0 is safe.
So we now pass the original expression and let Z3 do the computation as well. Independence depends on what you hand over. That the conditions are written out correctly is still something we trust.
-->

---

# <span class="tag mi">Proactive</span> Widening the referee's duties

| Decision re-checked | What a miss would cause |
| --- | --- |
| Range of `min` / `max` | Out-of-bounds array access |
| "This arithmetic does not wrap" | Wrong length computation |
| "Initialized up to here" | Kernel memory leak to user space |
| `sizeof` / `offsetof` / `alignof` | Misread structures |

**Once the path exists, putting the next decision on it is cheap**

<!--
Time: 30 s (total 10:13)
Once there is a path that writes conditions out and passes them to Z3, adding the next decision is cheap. We widened it to wraparound, initialized ranges and structure layout.
Initialization is especially important, because that check prevents kernel memory from leaking to user space.
-->

---

# In sync: the build re-checks decisions

<div class="flow">
<div class="box"><b>Kernel source</b></div>
<div class="arrow">&rarr;</div>
<div class="box"><b>Compile</b>Emits object code and<br>proof obligations together</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Z3</b>Build succeeds only if<br>all are <code>unsat</code></div>
</div>

**There is no separately written model, so little room to drift from the code**

| Measured on the whole kernel (at introduction) | |
| --- | --- |
| Places where the compiler inferred a value range | 1,790 |
| Conditions passed to Z3 (identical ones merged) | 513 |
| Z3 checking time | 3.6 s at first, 0.1 s when reusing results |

<!--
Time: 45 s (total 10:58)
Now, staying in sync with the implementation. For Z3 it is simple: the compiler emits the obligations while it compiles the kernel. No person writes a separate model. Change the source, and the conditions change too.
When we introduced this, ranges were inferred at 1790 places across the kernel. Merging identical conditions leaves 513, and checking them all takes 3.6 seconds. Reusing earlier results takes 0.1 seconds, so it can be part of every build.
-->

---

# Plant past defects to test Z3

`make range-obligation-control`

| Defect planted in the compiler | Counterexample Z3 must return |
| --- | --- |
| Unsigned subtraction has a negative lower bound (#935) | A huge, wrapped value |
| `m - 1` never wraps (#990) | `-1` when `m = 0` |
| 7 initialized bytes counted as 8 (#954) | Position `7` is uninitialized |

**If even one counterexample is missing, it fails**. The list grows with each defect

<!--
Time: 35 s (total 11:33)
Finally, we check that the referee is not asleep. We deliberately plant past defects in the compiler and require Z3 to produce a counterexample.
If only 7 bytes are initialized but the compiler counts 8, Z3 answers concretely that position 7 is uninitialized. Each new defect is added to this list. That is all for Z3.
-->

---

<!-- _class: invert agenda -->
<!-- header: "Intro | Z3 | **TLA+** | herd7 | Summary" -->
<!-- _header: "" -->

# TLA+ cases

<ol>
<li>1. Intro<small>Why start from defects?</small></li>
<li>2. Z3<small>Cases about values</small></li>
<li class="now">3. TLA+<small>Cases about the order of steps</small></li>
<li>4. herd7<small>Cases about memory ordering</small></li>
<li>5. Summary<small>Which tool when, and staying in sync</small></li>
</ol>

<!--
Time: 8 s (total 11:41)
Next, the TLA+ cases.
-->

---

<!-- _class: invert -->

# <span class="tag re">Reactive</span> Incident: input came, shell slept on

<table class="seq">
<tr><th></th><th>Shell</th><th>Interrupt</th></tr>
<tr style="color:#18203d;background:#fffaf0"><td>1</td><td>The receive buffer is empty. Time to sleep</td><td></td></tr>
<tr style="color:#18203d;background:#fffaf0"><td>2</td><td></td><td>Data has arrived</td></tr>
<tr style="color:#18203d;background:#fffaf0"><td>3</td><td></td><td>Whom to wake? Nobody is asleep yet</td></tr>
<tr style="color:#18203d;background:#fffaf0"><td>4</td><td><strong>Sleeps</strong></td><td></td></tr>
</table>

Each step is correct. **Only the order is wrong**

No out-of-bounds access, no use after free <span class="src">(#546)</span>

<!--
Time: 35 s (total 12:16)
Now TLA+. We had a defect where the shell did not respond to typed commands. The data had arrived, but the shell stayed asleep.
An interrupt came in the gap between deciding to sleep and actually sleeping. The wakeup notice was missed: a lost wakeup. Even a memory-safe language cannot prevent this.
-->

---

# We looked for the same shape, and found more

We reviewed every "check, then sleep" step, **one wait reason at a time** <span class="src">(#550)</span>

| Waiting for | Same gap? |
| --- | --- |
| UART receive | Yes (the first incident) |
| UART transmit | Yes |
| Network receive | Yes (rescued by retransmission) |
| Child process exit (`wait4`) | Yes |

Reproducing each one with a test is hard &rarr; **we want a tool that checks every order**

<!--
Time: 35 s (total 12:51)
We did not stop at one fix, and searched sideways for the same shape. The transmit side had it, the network had it, and waiting for a child to exit had it. The network was being saved by luck, because the peer retransmitted.
The gap is very narrow, so hitting each one with a test is hard work. This is where we first introduced TLA+.
-->

---

# What is TLA+? Try every possible order

**TLA+** is a language for writing designs. **TLC** is the **model checker** that examines them

<div class="flow">
<div class="box"><b>What people write</b>(1) Variables for the state<br>(2) Steps that may come next<br>(3) Properties to protect</div>
<div class="arrow">&rarr;</div>
<div class="box"><b>TLC</b>Follows (2) from (1) and<br>examines <strong>every</strong><br>reachable state</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Answer</b>If (3) is broken,<br>shows the <strong>steps</strong><br>that led there</div>
</div>

- Test: checks the **one order** that happened this time
- Model checking: checks **every order** of a small copy of the design

Official site: https://lamport.azurewebsites.net/tla/tla.html

<!--
Time: 40 s (total 13:31)
This is TLA+. It is a language for writing designs, not programs. You write three things: the state, the steps that may happen, and the properties to protect.
A tool called TLC follows every possible order. If a property is broken, it shows the steps that lead there. To examine everything, we write a small copy of the design, such as two CPUs and four processes.
-->

---

# The three steps to endless sleep that TLC found

A parent process waits in `wait4` for its child to exit

| | What happened | Parent | Child |
| --- | --- | --- | --- |
| Start | | Running | Running |
| Step 1 | Parent **decides**: "The child is still running. I will sleep" | Running | Running |
| Step 2 | Meanwhile the child exits. The parent is not asleep yet | Running | **Exited** |
| Step 3 | Parent **sleeps**. The child that would wake it is gone | **Asleep** | **Exited** |

Broken property `NoLostWakeup`: **the parent is never asleep while the child has exited**

TLC, not a person, came up with these steps. We checked the fix in the model too, **before fixing the kernel**

<!--
Time: 50 s (total 14:21)
Our first model was wait4, where a parent waits for its child to exit. Time runs from top to bottom.
The parent decides to sleep. Meanwhile, the child exits. The child tries to wake the parent, but the parent is not asleep yet. Then the parent sleeps, and nobody is left to wake it.
I did not teach it this order. TLC tried every order and found it. The fix is to check the child's state once more, under the lock, just before sleeping. We confirmed in the model first that this removes the counterexample.
-->

---

# Check the same model before and after the fix

There is **only one** model, `Wait4Block.tla`. Configuration files switch the fix on and off

| Configuration | Re-check just before sleeping | Required result |
| --- | --- | --- |
| `Wait4Block_unfixed.cfg` | `RECHECK = FALSE` (no) | **Violation** of `NoLostWakeup` |
| `Wait4Block_fixed.cfg` | `RECHECK = TRUE` (yes) | No error |

- **If the unfixed configuration passes**, the model can no longer express the defect
- Failing for another reason, such as a syntax error, does not count

Today, all **37 models** have a configuration that must fail

<!--
Time: 45 s (total 15:06)
There is one model. Whether the fix is included is a constant, so by swapping only the configuration file we check both before and after the fix. Since the model is the same, any difference in the result comes only from the fix.
If the problematic behavior disappears while we edit the model, the unfixed configuration starts to pass. That shows the model has gone blunt, so we treat it as a failure.
We now have 37 models, and past defects accumulate as configurations.
-->

---

# <span class="tag re">Reactive</span> The model was right. And yet...

Two CPUs used **the same kernel stack** at the same time <span class="src">(#609)</span>

- Stack ownership was already modeled in TLA+, and the check passed
- The defective path was listed in the mapping table, in the **"Omitted" column**

| Action | Kernel function | Omitted |
| --- | --- | --- |
| `ChildExit` | `kernel_process_child_exit` | The path that starts the parent directly, on the spot |

**Nowhere did it say why the path was omitted**

<!--
Time: 40 s (total 15:46)
This next example taught me the most. A defect appeared in a place that already had a model, and the model was passing.
The model was not wrong. The defective path was listed in the mapping table as omitted. But the table did not say why it was fine to omit it. The gap between model and implementation was not in what we wrote, but in what we left out.
-->

---

# Prevention: if you omit it, say why

This covers paths inside kernel functions that are **not included in the model**

| Valid reason to omit it from this model | What the build confirms |
| --- | --- |
| **Another model covers it** | That model and action exist |
| **Taking the path stops the kernel** | The function exists and contains the stop |
| **It does not affect the property this model protects** | The property exists and an explanation is written |

If none of the three applies, **the kernel build fails**

> **What you left out** matters as much as what you modeled

<!--
Time: 45 s (total 16:31)
The countermeasure was to require a reason for each omitted path. What is omitted is not always a whole function. In the defect we just saw, the function was mapped to the model, but one path inside it was omitted.
There are only three valid reasons to omit it from this model. Another model covers it. Taking it stops the kernel. It does not affect the property we protect. If none is written, the build fails.
Whether the explanation is right is for people to read and judge.
-->

---

# <span class="tag re">Reactive</span> A model that grows with each defect

TCP `accept`: the last ACK of the handshake may be delayed or lost

| Defect found | "Before the fix" configuration kept |
| --- | --- |
| Forgets an abandoned connection, so only the peer is connected (#876) | `forget` |
| Drops an ACK received by another path (#1371) **&larr; found by the model** | `routesynrcvd` |
| Cannot recover an ACK dropped while busy (#1399) **&larr; found by the model** | `busynoretx` |
| Another peer takes its place in the queue (#1961) | `steal` |

After we modeled the first one, **the model found the next two first**

<!--
Time: 40 s (total 17:11)
A model is not finished once written. Take TCP accept. The first defect really appeared, as a boot that hung. Once we modeled it, counterexamples showed us holes in other receive paths too.
The fourth needs two peers, so we added a second peer to the model. With each defect, the model grows a little.
-->

---

# <span class="tag mi">Proactive</span> A counterexample became a compile error

An operation that stops all CPUs. If it fails, wait a little and retry

<div class="flow">
<div class="box hot"><b>TLC's counterexample</b>Two CPUs retrying<br><strong>with interrupts masked</strong><br>wait for each other forever (#641)</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Back into the language</b>Write<br><code>requires_irq_unmasked</code><br>in the waiting function's type (#809)</div>
</div>

Calling it with interrupts masked is a **compile error**

- Model checking **finds the dangerous shape**
- The type system **makes that shape impossible to write, kernel-wide**

<!--
Time: 50 s (total 18:01)
This example best shows the strength of building both the OS and the language. When we modeled the retry of the operation that stops all CPUs, we got a counterexample: two CPUs retrying with interrupts masked wait for each other forever.
At the time, nothing in the kernel called it that way. But someone might in the future. So we wrote the condition in the function's type and made violations a compile error. Interrupt masking done in assembly, and indirect calls, are not visible to it today.
-->

---

# <span class="tag re">Reactive</span> It passed, but checked nothing

Property to protect in DMA: **the CPU and the device never own the same region at once**

| | CPU | Device | Property check |
| --- | --- | --- | --- |
| A real transfer | Does not own | **Owns** | Can tell whether they overlap |
| Our model (always) | Owns | **Does not own** | Overlap is impossible, so it always passes |

The device was **never handed a region**, so nothing was really checked <span class="src">(#778)</span>

Prevention: read TLC's coverage, and fail **if any action never runs** <span class="src">(#802)</span>

<!--
Time: 55 s (total 18:56)
Model checking itself can have defects. In DMA, data is corrupted if the CPU and the device own the same region at the same time. The model confirmed that this never happens, and passed.
But in the model, the CPU kept the region the whole time and never handed it to the device. If only one side ever holds it, they cannot overlap. This is called a vacuous truth.
So we now fail the check if any action never runs. When that is intentional, we write the reason and make it an exception. Model checking needed coverage too.
-->

---

# Sync 1: change the function, and the build stops

<div class="flow">
<div class="box"><b>TLA+ action</b><code>ChildExit</code></div>
<div class="arrow">&harr;</div>
<div class="box"><b>Kernel function</b><code>kernel_process_child_exit</code></div>
<div class="arrow">+</div>
<div class="box good"><b>Review stamp</b>Hash of the function body</div>
</div>

1. Someone changes a mapped function
2. The hash no longer matches, and **the kernel build fails**
3. A person compares it with the model and stamps it again

It only tells us that **a review is needed**. Whether it is right is for people to judge

<!--
Time: 35 s (total 19:31)
Now, staying in sync with the implementation. People write TLA+ models by hand, so this is harder than with Z3. We use three methods.
The first is a mapping table. For each action we write the corresponding function and a hash of its body. Change the function and the build stops, and you cannot go on until you review the model. A change to comments alone does not stop it.
-->

---

# Sync 2: check real kernel traces with TLC

<div class="flow">
<div class="box"><b>Real kernel</b>QEMU / Raspberry Pi 5</div>
<div class="arrow">&rarr;</div>
<div class="box"><b>Execution trace</b>Records the changed state<br>at each lock release</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>TLC</b>Can the model produce<br>the same trace?</div>
</div>

- Recorded: process states, stack owners, and where each CPU is
- If even one step is not in the model, **the test fails**

It can only vouch for **the paths that were actually taken**

<!--
Time: 40 s (total 20:11)
The second is checking execution traces. The running kernel records its state changes each time it releases the lock. We pass them to TLC and check whether the model's transitions alone can produce the same trace.
The rules exist only in TLA+, so the checker cannot drift on its own. But it says nothing about paths that were not taken.
-->

---

# The kernel found a gap in the model

Under heavy load, the trace check failed just once <span class="src">(#1831)</span>

```text
no behaviour of StackOwnership.tla takes this locked hold
```

- On exit, a child was handing the CPU to **a parent that was not waiting**
- **The kernel was right, and the model lacked a transition**

Prevention: add the transition, and **keep that trace as a regression test**

> The model corrects the code, and the code corrects the model

<!--
Time: 40 s (total 20:51)
This check caught a rare failure. There was a path taken only under heavy load, and the model did not know that transition. We investigated: the kernel behaved as intended, and it was the model that was incomplete.
We added the transition to the model and saved that trace, as a test that must fail if the transition is removed. The model and the implementation correct each other.
-->

---

<!-- _class: gen -->

# Sync 3: one source for types and model

**Written by people**: "InFlight" can return to "Ready" given evidence of "Done"

```takibi
transition reclaim(InFlight[req], Done[req]) -> Ready;
```

<div class="cols">
<div>

**Generated Takibi code**

```takibi
fn RxTransfer_reclaim(
    s: RxTransfer_InFlight[..., req],
    w: RxTransfer_Done[req]    // evidence
) -> RxTransfer_Ready[...] {
    RxTransfer_Done_spend(w);
    reclaim(s);
    __protocol_dma_finish_rx(s.memory);
    ...
```

Calling it without evidence is a **compile error**

</div>
<div>

**Generated TLA+ model**

```tla
reclaim ==
    /\ phase = "InFlight"
    /\ event = "Done"     \* evidence
    /\ phase' = "Ready"
    \* __protocol_dma_finish_rx
    /\ dirty'  = dirty \ held
    /\ cached' = cached \ held
    ...
```

**TLC checks** every possible order

</div>
</div>

<!--
Time: 55 s (total 21:46)
The third is a way to avoid writing things twice. The single line at the top is the declaration a person writes. It is the transition that returns a region to the CPU after the device has finished receiving into it.
Both the Takibi code on the left and the TLA+ model on the right are generated from it. On the left, the evidence of completion is an argument, so the call does not compile without it. On the right, the same thing is a condition of the transition. The cache step at the end appears on both sides too.
Both are excerpts of what is really generated. I only added the "evidence" comments. Today this is mainly used for talking to devices. We trust the generator to be correct.
-->

---

<!-- _class: invert agenda -->
<!-- header: "Intro | Z3 | TLA+ | **herd7** | Summary" -->
<!-- _header: "" -->

# herd7 cases

<ol>
<li>1. Intro<small>Why start from defects?</small></li>
<li>2. Z3<small>Cases about values</small></li>
<li>3. TLA+<small>Cases about the order of steps</small></li>
<li class="now">4. herd7<small>Cases about memory ordering</small></li>
<li>5. Summary<small>Which tool when, and staying in sync</small></li>
</ol>

<!--
Time: 8 s (total 21:54)
Third, the herd7 cases.
-->

---

<!-- _class: invert -->

# <span class="tag mi">Proactive</span> A hole the model and QEMU miss

```text
CPU 0                  CPU 1
text  = new log        s = state   -> "published"
state = published      t = text    -> the old log!?
```

- **TLA+ model**: assumes steps happen atomically, in the order written
- **QEMU**: does not reproduce weak memory ordering defects
- **Arm CPU**: allows this result (it is not a CPU defect)

What led us here was not a defect, but **a hole found by comparing the tools' assumptions** <span class="src">(#645)</span>

<!--
Time: 40 s (total 22:34)
Last is herdtools7. To be honest, this one is proactive, not recurrence prevention.
Our TLA+ models assume that steps happen in the order written. QEMU does not reproduce this kind of defect either. But on an Arm CPU, you may see the published mark while the contents are still old. We noticed this hole before building a lock-free log, and introduced the tool.
-->

---

# What is herd7? It checks what a CPU allows

**Memory model**: the rules for how reads and writes may appear to other CPUs

<div class="flow">
<div class="box"><b>litmus test</b>A few instructions per CPU<br>+<br>a result that must not happen</div>
<div class="arrow">&rarr;</div>
<div class="box"><b>herd7</b>Compares it with<br>the Arm memory model</div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>Answer</b><code>Never</code>: cannot happen<br><code>Sometimes</code>: can happen</div>
</div>

- **herdtools7** is the tool suite that includes herd7
- It does not run on the target. An x86 PC can examine Arm instructions

Official site: https://github.com/herd/herdtools7

<!--
Time: 40 s (total 23:14)
This is herd7. A CPU has rules about the order in which its reads and writes may appear to other CPUs. That is the memory model.
We give herd7 a few instructions per CPU and a result that must not happen. It answers whether the Arm rules allow that result. Never means it cannot happen, and Sometimes means it can.
-->

---

# One weaker instruction: Never to Sometimes

```text
 P0: writer                          | P1: reader
 STLR  X0,[X1]     (write text)      | LDAR X2,[X3]  (read state)
 CASAL X4,X2,[X3]  (publish state)   | LDAR X0,[X1]  (read text)
exists (1:X2=2 /\ 1:X0=0)
```

`state`: 1 = being written, **2 = published** &emsp; `text`: **0 = old**, 1 = new

`exists` means: the reader saw `state` = **2 (published)**, yet `text` = **0 (old)**

| Writer publishes with | Reader checks with | herd7's answer |
| --- | --- | --- |
| `CASAL` (compare and swap, **ordered**) | `LDAR` (load, **ordered**) | **Never** |
| `CAS` (compare and swap, unordered) | `LDAR` (load, ordered) | Sometimes |
| `CASAL` (compare and swap, ordered) | `LDR` (load, unordered) | Sometimes |

<!--
Time: 75 s (total 24:29)
We give herd7 a few lines of assembly and a result that must not happen. This is called a litmus test. The last line, exists, is the result that must not happen. 1:X2 is the reader's register X2, which holds the state it read. 2 means published. X0 holds the text it read, and 0 means it is still old. CASAL replaces a value if it is the expected one. "Ordered" means that it keeps surrounding reads and writes from overtaking it. The setup of immediate values is omitted.
The correct version is Never: it cannot happen under the Arm memory model. Weaken a single instruction, and it becomes Sometimes. On real hardware we could say that it did not happen in billions of runs, but not that it cannot happen. That is the strength here. Note that the answer is about this small program.
-->

---

# We wrote the checks before the log

Four properties, plus versions with weakened instructions: **11** litmus tests <span class="src">(#613)</span>

<div class="flow">
<div class="box"><b>TLA+</b>Are the steps to reserve,<br>publish and reuse correct?</div>
<div class="box"><b>herd7</b>Can Arm instructions<br>keep those steps?</div>
<div class="box"><b>Linear types</b>Is each reserved region<br>published exactly once?</div>
</div>

**We also learned where weakening is safe**

- One `STLR` (store, ordered) stays `Never` even as `STR` (store, unordered)
- We can discuss memory ordering **from check results, not from intuition**

<!--
Time: 35 s (total 25:04)
For the log, we wrote the model and the litmus tests before the implementation. One mechanism is examined at three layers: the steps with TLA+, memory ordering with herd7, and usage with linear types.
Besides finding defects, we learned where weakening is safe. We can discuss with evidence whether an instruction that is too strong can go.
-->

---

# In sync: compare with the kernel's machine code

<div class="flow">
<div class="box"><b>litmus test</b><code>STLR</code> (write)<br>&rarr; <code>CASAL</code> (publish)</div>
<div class="arrow">&harr;</div>
<div class="box"><b>Mapping table</b>Which function touches<br>which variable</div>
<div class="arrow">&harr;</div>
<div class="box"><b>Kernel machine code</b>Disassembled</div>
</div>

What we check: **the instruction**, **the variable it touches**, and **the call order**

- Confirmed with **7 planted defects**, such as `CASAL` changed to the unordered `CAS`, or publishing first
- We dropped running litmus tests on hardware, and spent the effort here

<!--
Time: 45 s (total 25:49)
To stay in sync, we disassemble the compiled kernel and check that the same instructions as in the litmus test are used on the same variables in the same order. Both compiler mistakes and kernel changes are caught here.
At first we planned to run litmus tests on real hardware as well. But that mostly reveals problems on the CPU side. I want to know about problems in my own kernel, so I put this first.
-->

---

# <span class="tag re">Reactive</span> Two days ago, another ordering bug

`publish_begin` starts rewriting a record. **The compiler** got its code wrong <span class="src">(#2048)</span>

<div class="flow">
<div class="box hot"><b>Before</b><code>STLR</code> clears the number<br>(orders only what comes <strong>before</strong> it)<br>Write the contents<br><br>Other CPUs <strong>may see the contents first</strong></div>
<div class="arrow">&rarr;</div>
<div class="box good"><b>After</b><code>STLR</code> clears the number<br><strong><code>DMB ISHST</code></strong> (orders writes before and after)<br>Write the contents<br><br>herd7: a torn read is <code>Never</code></div>
</div>

- **A review** found it. Litmus tests protect only the places they cover
- **herd7 confirmed the fix, on both Arm and RISC-V**

<!--
Time: 50 s (total 26:39)
Then two days ago, on December 24, a memory ordering defect appeared somewhere else. STLR keeps the order of accesses before it, but has no effect on accesses after it. So the new contents could become visible before the number was cleared.
A source code review found it. Places without a litmus test are not protected. But because the tool was already there, we could quickly confirm that the fix is right on both Arm and RISC-V.
-->

---

<!-- _class: invert agenda -->
<!-- header: "Intro | Z3 | TLA+ | herd7 | **Summary**" -->
<!-- _header: "" -->

# Summary

<ol>
<li>1. Intro<small>Why start from defects?</small></li>
<li>2. Z3<small>Cases about values</small></li>
<li>3. TLA+<small>Cases about the order of steps</small></li>
<li>4. herd7<small>Cases about memory ordering</small></li>
<li class="now">5. Summary<small>Which tool when, and staying in sync</small></li>
</ol>

<!--
Time: 8 s (total 26:47)
Finally, the summary.
-->

---

# In common: always keep a broken version

| | Expected from the good version | Expected from the broken version |
| --- | --- | --- |
| **Z3** | `unsat` | `sat` and concrete values |
| **TLC** | No error | Invariant violation and steps |
| **herd7** | `Never` | `Sometimes` |

A pass alone does not show that the check is working

**It passes only once the version with a past defect planted in it fails**

<!--
Time: 30 s (total 27:17)
Let me sum up. We used all three tools in the same way: write down what must not happen, and let the machine look for a counterexample. We wrote no proofs.
And we always keep a broken version. The good version passes, and the broken version fails for the expected reason. Only both together count as a pass.
-->

---

<!-- _class: dense -->

# Which tool when

| | Z3 | TLA+ / TLC | herd7 |
| --- | --- | --- | --- |
| **Examines** | Values and expressions | Order of steps | Memory ordering |
| **Strength** | Can be fully automatic | Counterexample comes as steps | Can say "cannot happen" |
| **Cannot see** | Ordering problems | Memory ordering, omitted paths | Anything beyond a few instructions |
| **People write** | A condition generator | Model and mapping table | A few lines of assembly and a mapping table |
| **Result covers** | Conditions written out | Up to the chosen size | The small program written |
| **Suits** | Ranges, wraparound, layout | Lost events, hangs | Lock-free publication |

<!--
Time: 40 s (total 27:57)
Here is when to use which. With Z3, once you build the condition generator, everything is automatic. With TLA+, people must write the model, but counterexamples come out as steps, so they help design discussions. herd7 takes only a few lines, but those few lines are all it sees.
None of these results proves the whole kernel. We use them knowing what they cover. Feel free to take a photo of this table.
-->

---

# Staying in sync: what is checked, what is trusted

| | Checked by machine | Trusted |
| --- | --- | --- |
| **Z3** | Every condition from the kernel's decisions | That conditions are written out correctly |
| **TLA+ mapping table** | Function changes, and that omissions have reasons | The reviewer's judgment |
| **TLA+ trace check** | Paths actually taken | Paths not taken |
| **TLA+ generation** | Types and model come from one declaration | The generator |
| **herd7** | Instructions, variables, call order | That the mapping table represents the property |

**Not eliminating drift, but widening the range where we notice it**

<!--
Time: 30 s (total 28:27)
Here are the ways of staying in sync, side by side. The right column is the important one. Every method still has something we trust.
We cannot show a perfect match. We aim to widen the range where we notice drift, and to write down what we trust.
-->

---

# Only 7% ended up at model checking

Of 685 kernel defects, the **474** that got a recurrence prevention measure

| Countermeasure | Count | Share |
| --- | --- | --- |
| Types and compiler checks | 174 | 37% |
| Tests | 135 | 28% |
| Build-time checks | 132 | 28% |
| **Model checking** | **33** | **7%** |

Tests or running the kernel found **only 6** of those 33. The rest came from reviews

> Reserve it for defects that **types cannot express and tests rarely reproduce**

<!--
Time: 50 s (total 29:17)
Takibi records every defect in a ledger. Only 7% ended up at model checking. It is odd to say this in a talk on formal methods, but model checking is not the main character.
Still, most of those 33 were not found by tests. They are few, but they are in places other means can hardly reach.
Two cautions. This is a result of our types-first policy, so the numbers do not rank the methods. And Z3 has no category of its own. It is mostly counted under build-time checks.
-->

---

<!-- _class: invert -->

# Lessons so far

1. **Start from defects** -- decide what to prevent next, not which method to use
2. **Choose the cheapest method first** -- types if types can express it, formal methods for the rest
3. **Keep broken versions** -- check that the checks are working too
4. **Build ways to notice drift** -- and write down what you trust

## Steady recurrence prevention, toward high quality at a realistic cost

[github.com/takibi-lang/takibi](https://github.com/takibi-lang/takibi)

<!--
Time: 40 s (total 29:57)
To sum up: do not make using formal methods the goal. Start from defects. Choose the cheapest method first. Keep broken versions, and confirm that the checks are working. And make drift from the implementation noticeable.
I believe that if we keep preventing recurrence, starting from methods that find many bugs for little effort, we can approach high quality at a realistic cost. Thank you.
-->
