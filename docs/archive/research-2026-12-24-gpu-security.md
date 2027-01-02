# Is a shared GPU painter safe?

24 December 2026 · on zui `d475187`, for the [GPU painter](research-2026-12-24-gpu-ui.md) that every app would share.
The question was whether one app could use it against another, or against the desktop, and what an app on the internet
would change. [How it works now](../concepts/gpu.md) and [the plan](../gpu-plan.md) follow from this page.

**Measured** means tried on one PC (an RTX 3060, NVIDIA's open driver 620.85.02, Linux 7.3, Landlock 11). **Source** means
read in somebody's code or paper. **Proposal** means neither.

**Start here.**

1. **Yes, it can be safe, but only if it is built for it.** The first trial wasn't. One app could read another's letters,
   change them, and stop the whole screen for 13 seconds (measured, section 2). All three are closed now, and each has a test.
2. **It can be safer than a GPU in every app.** A driver is millions of lines that run with high rights. With a painter, an
   app never touches it. With GPUI or Rune every app does.
3. **An app on the internet needs a lock of its own first.** On a usual Linux desktop any app can read the files and the
   memory of every other app of the same user. No painter changes that (section 5).
4. **Some risk stays:** a hole in the driver that can be reached with sound shapes, what timing gives away, and drivers
   nobody has tried yet (section 6).

## 1. What there is to protect, and from whom

What an app shows: a password as it is typed, a message, a bank's page. That the screen goes on working. And the painter
itself, because it sees every app's letters and holds the driver.

We take an app for hostile. It may have a hole that a web page got through, or be bad from the start. It has the
painter's socket and may send anything. It isn't allowed to open the card itself; that is the app's own lock to see to.

The other way round, apps trust the painter with what they show, as they trust the compositor.

## 2. Attacks on the first trial

The trial of the day before was made to measure speed. It took what an app sent much as it came.

| Attack | What happened (measured) | Now | Test |
|---|---|---|---|
| Show a letter another app sent, by its place in the shared atlas | 64 of 64 pixels read back exactly | Each app has textures of its own. It names a mark by number, and the painter looks up the place | `one app can't show or change what another one sent` |
| Write over another app's letter | Worked: a window could be made to say something else | The painter chooses the place. A number in use can't be sent again | the same, and `an app reaches only the marks it sent` |
| Send 16,384 sound shapes, each as large as a 4K window | 12.5–14 s of the card's time with shadows, 2.3 s with plain boxes. Nothing else can draw meanwhile | Every frame's work is added up first. More than 40 windows' worth is refused, about 9 ms at 4K | `a frame that would hold up the card is refused` |
| Shapes of random bytes, and numbers that are no numbers | No fault in 2,000 frames | Refused before the card sees them | `fuzz: the gate`, `noise` |
| Change a shape after it was checked | Not tried on the trial | Each is copied once, and only the copy is looked at | `a hostile app loses its line` |
| Cut the shared memory short, so that the painter crashes reading it | Not tried on the trial | The painter makes the memory and seals its size | `a desk keeps its size` |
| Look for others' pixels in new video memory | 0% of 256 MB held a marker that another process had left, three times | Cleared all the same: other drivers may differ | `new sheets are empty` |

Changing memory between the check and the use is the classic one. Chromium's
[report on WebGPU](https://chromium.googlesource.com/chromium/src.git/+show/HEAD/docs/security/research/graphics/webgpu_technical_report.md)
tells of several such holes in its GPU process, and gives the same rule: copy, then check the copy (source).
[Wayland met the memory one](https://gitlab.freedesktop.org/wayland/wayland/-/merge_requests/185) and settled on seals too (source).

Leftover memory is real elsewhere. [LeftoverLocals](https://kb.cert.org/vuls/id/446598) read other programs' data from
Apple, AMD and Qualcomm GPUs in 2023, though not from NVIDIA's
([how](https://blog.trailofbits.com/2024/01/16/leftoverlocals-listening-to-llm-responses-through-leaked-gpu-local-memory/), source).

## 3. Three more, found while building

- **A file as a weapon.** An app can send open files over a Unix socket. When the painter drops one, the kernel may wait
  for whoever made it: a socket told to linger, or a disk that is really a program. So the painter tells the kernel to refuse
  files (`SO_PASSRIGHTS`, Linux 6.16), and before that it reads in a way that never takes them.
- **Answers nobody reads.** Files on their way count against the painter's own limit. An app that never reads its answers
  could use it up for everyone. Its socket now holds only a few answers, and then the painter hangs up.
- **Not every driver keeps still.** NVIDIA's opens `/dev/nvidiactl` anew for each picture that another process shall see.
  So the lock leaves out this one file, which the painter has open anyway (measured; the first try, with everything shut,
  got no pictures at all).

## 4. If someone gets into the painter all the same

Chromium's [rule of two](https://chromium.googlesource.com/chromium/src/+/HEAD/docs/security/rule-of-2.md) allows
at most two of these: input from strangers, a language without memory safety, and high rights. The painter has the first. zui is
built with checks on every index and every sum, but the driver is C. So the rights had to go.

`zui.os.confine.lock` takes them away once the card is open and before the first foreign byte is read:

| | Tried from inside (measured) |
|---|---|
| Open any file but `/dev/nvidiactl` | refused |
| Open a connection, signal another program | refused |
| Start a program | refused |
| Get memory that can be run | refused |
| Any kernel call beyond a list of about forty | refused |
| Another app of the same user reads the painter's memory | refused |

The painter won't start if one of these locks doesn't hold. Chromium's GPU process has
[a list like it](https://chromium.googlesource.com/chromium/src/+/HEAD/sandbox/policy/linux/bpf_gpu_policy_linux.cc), a much longer
one (source). A shorter one is possible because the painter does one thing.

There is also less in there to misuse. Beside NVIDIA's driver the system's EGL loads Mesa's too, and LLVM with it. The painter keeps those
out when the card is NVIDIA's: 28 MB less code in the process (measured).

What would be left to someone inside: what apps show while they are there, and the driver. That is why apps on the internet get
a painter of their own (section 5).

## 5. Before the first app on the internet

On a usual desktop, apps of one user aren't kept apart. On the test PC any of them could read another's memory
(`ptrace_scope` is 0) and all of the user's files, and open the card (`/dev/nvidia*` is open to everyone) (measured). That is
harmless as long as every app is offline and one's own. It ends with the first app that reads something from the internet.

And the driver is worth keeping away from. [CVE-2026-65152](https://github.com/NVIDIA/product-security/blob/main/2026/5950/5950.md),
fixed in 620.73.04, let any program that may open the card gain rights (source).

For such an app, in this order (proposal):

1. **It locks itself in** with the same `os.confine`, after loading its fonts and settings. No files but its own folder, and no
   card. It gets its connections (Wayland, painter, network) before the lock, or handed over.
2. **What reads the network is another process** than what has the window and the keys, the more so if it has to decode pictures.
3. **It has another painter** than the offline apps. A second process costs memory once, and only while such an app runs.
4. **TLS and decoders are never written here.** They come from a library that somebody maintains, and stay behind the lock.

## 6. What stays

- **A hole in the driver, reached with sound shapes.** The painter runs one small program, with rectangles as its only input. That
  is far less than a driver takes from an app of its own, but not nothing. Keep the driver up to date.
- **What timing gives away.** Programs that share a GPU can tell something about each other from how long things take.
  [Rendered Insecure](https://www.cs.ucr.edu/~nael/pubs/ccs18.pdf) told apart websites that way, and guessed at typing (source). Limits on how often an
  app is heard make it harder. No one has a full answer.
- **An app may be a nuisance.** It can keep its share of the card busy, and connect four times. Many at once slow the
  screen. A program that runs as you can do worse without the painter.
- **One painter, one failure.** If it goes, each app is told and paints on the processor (`when the painter is killed`).
- **Only NVIDIA has been tried.** On AMD and Intel the list of calls may lack something. It then fails closed: no painter.
- **Nobody else has looked.** The same hands wrote the painter and the attacks. Before the first app on the internet, someone
  else should try.

## 7. How it was tested

`zig build test-gpu` needs no card: every rule by name, then random apps against the painter. 80,000 rounds passed with
`-Dfuzz-rounds=20000`. `zig build test-card` starts the real program, locked in, on the real card. An app that writes noise, goes on
writing while the painter reads, and connects again when it is thrown out got about 1,000 connections and 4,000 frames in
three seconds. An honest app beside it had each of its frames, the slowest after 2 ms, and all of them right. `zig build test-os`
tries the lock from inside.
