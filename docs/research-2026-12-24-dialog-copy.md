# Writing RyOS dialogs, permissions and errors

24 December 2026 · Research and proposed English copy · Review of all 16 examples in `qs.png`

**Keep the task visible until it ends. Put the consequence where people make the decision. Say only what the system knows.** These three rules would fix the most serious problems in this sheet.

The short questions are often good. “Change the time zone?” names the task. “Shut down?” with no open apps needs no extra sentence. The hardest cases are where RyOS knows something important and leaves it out, or where it sounds more certain than the evidence allows.

| What the person sees | What they still need to know |
|---|---|
| Wrong password | Which request am I answering? Whose password? Did the system actually reject it? |
| Clear clipboard history? | Will I still be able to paste the thing I just copied? |
| Someone else may still be logged in. | Did RyOS detect another session? Can I finish shutting down? |
| Press the new keys | What will these keys do after I save? |

Start with the [proposed copy for all 16 examples](#the-16-examples), the [error rules](#how-much-to-say-when-something-fails) or the [engineering handoff](#engineering-handoff). For implementation, see the [shell call paths](#shell-call-paths), [seven app reviews](#seven-apps) and [tests to change](#tests-to-change). The proposed screens have not been built or tested with users.

## What the research says

### Attention is limited, especially when every request looks familiar

- **People scan for landmarks.** [Nielsen Norman Group’s eye-tracking observations](https://www.nngroup.com/articles/layer-cake-pattern-scanning/) describe people finding relevant content by scanning headings. That work studied web pages. A useful desktop test is to cover the body and read the title and buttons together. Can you predict what either choice does? Then uncover the body. Does it add a fact that could change your choice?
- **Routine interruptions can weaken later warnings.** In [Vance and colleagues’ SOUPS study](https://www.usenix.org/conference/soups2019/presentation/vance), habituation to frequent ordinary notices carried over to a new, similar-looking security warning. Keep consistent controls, but reserve a recognizable system-owned area for privileged requests. Avoid giving every correction the same visual urgency as a risk of data loss.
- **Timing and context affect permission decisions.** [Cao and colleagues](https://www.usenix.org/conference/usenixsecurity21/presentation/cao-weicheng) followed 1,719 Android users across 10 countries and regions for 30 days. Unexpected requests were more than twice as likely to be denied. This is an association on mobile. For RyOS, ask at the point of use, connect the prompt to the action and let people decline unexpected requests safely.
- **A click is weak evidence of understanding.** [Felt and colleagues’ Chrome warning study](https://research.google/pubs/improving-ssl-warnings-comprehension-and-adherence/) improved safe choices while comprehension remained poor. Evaluate both the decision and the explanation a person gives for it. A higher approval rate alone tells us very little.

These findings support design hypotheses. They do not establish a universal reading order, word count, color or timeout for RyOS.

### Where desktop conventions agree and differ

[Apple’s alert guidance](https://developer.apple.com/design/human-interface-guidelines/alerts) and [GNOME’s dialog guidance](https://developer.gnome.org/hig/patterns/feedback/dialogs.html) favor fewer interruptions when reversal is easy. [Windows dialog guidance](https://learn.microsoft.com/en-us/windows/apps/design/controls/dialogs-and-flyouts/dialogs) connects the title to the choices and recommends giving the body a separate job. [KDE’s status guidance](https://develop.kde.org/hig/status_changes/) starts even earlier. Prevent the error where possible and show successful changes in the thing that changed.

Some details vary. Windows puts the safe closing action on the right. The supplied RyOS screens put Cancel on the left. Keep the familiar RyOS order throughout the shell, follow locale direction, and choose keyboard focus separately. The safest action can receive focus without moving a button between screens.

## Choose how to tell someone

First ask whether the person can continue, whether they must decide now, and whether they can recover if they miss the message.

| Situation | Where it belongs | RyOS example |
|---|---|---|
| The change is visible and complete | Update the control or content | After saving a shortcut, show Ctrl + Shift + J in the row. No “Success” dialog. |
| Work is underway | Status beside the affected item | “Connecting to Maple…” Keep the network identifiable and prevent duplicate requests. |
| One input needs correction | Text beside the field | “Ctrl + Shift + J is already used for Take a screenshot. Press another shortcut.” |
| A reversible change needs brief feedback | Temporary message with a real Undo action | “Removed from favorites” with Undo, if the item can be restored. |
| A condition persists while other work can continue | Persistent message in the relevant panel | “Wi-Fi is off” with Turn on Wi-Fi when available. |
| A background task finishes while the user is elsewhere | Notification that opens the affected item | “Download failed” with a route back to Downloads. Hide sensitive details on the lock screen. |
| A decision blocks an operation or irreversible loss is possible | Dialog attached to that task | Clearing the clipboard, authorizing a system change, or keeping a new display mode. |
| Another window must be used to resolve the issue | Nonblocking status that stays available | Waiting for Folio to close. Let the user reach its save prompt. |

If missing a temporary message leaves someone stranded, keep the issue visible at its source. Avoid announcing the same event through a dialog, a banner and a notification. See [GNOME toasts](https://developer.gnome.org/hig/patterns/feedback/toasts.html) and [notifications](https://developer.gnome.org/hig/patterns/feedback/notifications.html).

## Name the thing, the action and the outcome

Choose the vocabulary before writing individual strings. Use terms people already search for and say when describing a task. Check them against support requests, Settings search and short naming interviews. [GOV.UK’s naming research](https://www.gov.uk/service-manual/design/naming-your-service) provides a useful method for finding those words. [KDE’s text guidance](https://develop.kde.org/hig/text_and_labels/) explains when precision matters more than shortening.

| Part of the interface | Editorial rule | Example |
|---|---|---|
| Destination or object | Use a stable noun phrase. Match the page, search result and help text. | Clipboard history |
| Command | Start with the action. Keep the object if the control can stand alone. | Clear clipboard history |
| Decision | Ask about the outcome the person is choosing. | Clear clipboard and history? |
| Input task | Name the target and put the instruction nearby. | Shortcut for Clipboard history · Press a key combination. |
| Progress | State what is happening and to what. | Connecting to Maple… |
| Failure | Name the failed outcome. Put a correctable field issue at the field. | Couldn’t connect to Maple |
| Completed state | Use the resulting state when useful. | Connected to Maple |

**Use sentence case as the RyOS house style.** Preserve app names, network names, acronyms, commands, paths and key names exactly. Use a question mark for a choice. Use a period for a full explanatory sentence. Ordinary labels and buttons need neither. Keep the tone calm, direct and free of blame. Skip “Oops”, “Attention”, “Are you sure?” and “An error occurred” when they displace useful words.

**Keep one meaning per verb.** Open launches or displays something. Connect joins a network. Save commits an edit. Keep accepts a trial that is already active. Revert restores the prior state. Remove needs a scope such as “Remove from favorites”. Delete means the underlying item goes away. Unmount, eject and power off are different operations. A shorter familiar word is a poor trade if it implies the drive is safe to unplug when that is unknown.

**Use Allow for an actual grant.** “Allow Maps to use your location?” can take “Don’t allow” and “Allow” if those are the choices. For a particular operation use “Change time zone”, “Run as root” or “Shut down”. Use Cancel to abandon a pending task, Close to dismiss a finished report, and Try again only when the control really repeats the failed step. If dismissing a request differs from denying future access, name each outcome.

## How to fit the information into a small dialog

1. **Anchor the task.** Name the requester when it matters, then the action and target. A small app icon alone cannot carry identity. Keep this area stable while typing, waiting or recovering.
2. **Add the fact that might change the answer.** Scope, data loss, privilege, duration or what happens on timeout belongs here. Start with one short sentence. Add another only when it answers a different question. Leave the area empty when there is nothing useful to add.
3. **Label the input permanently.** A password hint vanishes as soon as the first character is entered. Put the account or network label outside the input and give the eye control a changing accessible name, “Show password” or “Hide password”.
4. **Put a correction where it can be made.** Preserve the request, move focus to the affected control if needed and say what can be done. A failure of the entire operation belongs at the task level.
5. **Name the choices.** Make the safe exit obvious. Give the consequential action enough room. Put diagnostic detail behind an explicit disclosure only if the visible information already supports an informed decision.

These are editing defaults. A serious consequence must survive a narrow layout, a longer translation and larger text. Let the surface grow before cutting essential information.

## The 16 examples

Read left to right, top to bottom in the supplied image. These are proposed visible strings. Braced names stand for runtime values. Some rows need better information or different controls before the copy can ship. The source checkout used to produce the examples has continued to change, so the image is the reference for the original wording.

### Row 1 · System permissions

| # | Title | Supporting text and input | Choices |
|---|---|---|---|
| 1 | **Change the time zone?** | Show Settings as the requester if established. **Your password** | Cancel · Change time zone |
| 2 | **Run `id` as root?** | Show the requesting app if established. “This command will run with administrator privileges.” **Your password** | Cancel · Run as root |
| 3 | **Run `btrfs` as root?** | “Requesting app unknown.” Show the reported command below. **Root password** | Cancel · Run as root |
| 4 | **Can’t verify the requested change** | “RyOS can’t tell which permissions would change. No access has been granted.” | Cancel · View details |

**1.** The original title works. Replace “Allow” with the operation. Use “Change the time zone to {zone}?” only when the request reliably supplies the new value. The example carries an action ID, without a destination. “Your password” describes the signed-in account in this fixture.

**2.** The icon and the command are different things. In the example a terminal is associated with the request, and the command is `/usr/bin/id`. Keep the command recognizable to someone who typed it. Show a reliable executable path and material arguments before consent, particularly if the path is unexpected. Avoid claiming the requesting terminal itself is being elevated.

**3.** The command in the example is short enough to show in full. Use a selectable, wrapping text area with an explicit “Reported command” label.

    /usr/bin/btrfs subvolume snapshot / /.snapshots/today

For a dedicated snapshot operation with verified parameters, prefer **Create a snapshot of /?** and “The snapshot will be saved to `/.snapshots/today`.” Use **Create snapshot**. A generic command prompt lacks that guarantee. Never turn a command string into a trusted promise. The target account and the account supplying a password can differ.

**4.** “Allow this as root?” conceals the decision. The sample uses a fictional action ID and broad policy wording. It gives no specific rule, permission change or duration. The example above proposes **withholding authorization** when the system truly cannot identify the operation. Only say that no access was granted when the system guarantees that outcome. View details opens the available evidence without authorizing it. This is a product and security decision requiring implementation.

An unfamiliar action ID alone does not justify blocking legitimate third-party requests. If a trusted policy provides a meaningful localized description, present it intact alongside the requester and scope. If the system knows the operation but cannot identify the app, label that uncertainty separately as in example 3. Never infer permanent access from vague prose.

### Row 2 · Passwords and retries

| # | Stable title | Supporting text and input | Choices |
|---|---|---|---|
| 5 | **Change the time zone?** | **Your password** · “Couldn’t verify your password. Try again.” | Cancel · Change time zone |
| 6 | **Open {app} as administrator?** | **Your password** · “Too many attempts. Try again in 7 seconds.” | Cancel · Open as administrator, unavailable during the wait |
| 7 | **Open {app} as administrator?** | “This app will be able to change system files.” **Your password** | Cancel · Open as administrator |
| 8 | **Connect to Maple?** | **Wi-Fi password** | Cancel · Connect |

**5.** The fixture is the time-zone request after a failed attempt. Keep the requester, task and action visible. Use the example text for an unresolved verification result when retry is possible. If a password mismatch is confirmed, “Incorrect password. Try again.” is enough. A broken verification service needs a different message.

**6.** This is a paused app launch. Keep the app name and access consequence from example 7. Update only the remaining time, keep Cancel available and tell assistive technology once when another attempt is possible. At zero, remove the wait message and enable entry. Never submit automatically. Avoid “Account locked” for a local delay on this request.

**7.** Match the launcher command **Open as administrator**. Keep `sudo` available in details for troubleshooting. The sample app name is intentionally long. Let the name wrap or give it its own row under “Open as administrator?” and make the full name available before approval. If necessary, stack the buttons. A shorter “Open” loses the most important difference from a normal launch.

**8.** The placement by the network menu already establishes context. Keep the network name in view while typing. On submission show “Connecting to Maple…” in the same surface. On failure choose a reason from the error rules below. Preserve the SSID exactly and use “Hidden network” only for a network known to be hidden.

### Row 3 · Shutting down

| # | Title | Supporting text | Choices |
|---|---|---|---|
| 9 | **Shut down?** | “5 apps will close. Save your work first.” | Cancel · Shut down |
| 10 | **Shut down?** | Omit the body. | Cancel · Shut down |
| 11 | **Waiting for 4 windows to close** | “Check Folio for unsaved work. Shutting down now may discard changes.” | Cancel shutdown · Shut down anyway |
| 12 | **Couldn’t shut down** | “RyOS needs authorization to shut down.” | Close |

**9–10.** Keep these. They demonstrate useful restraint. Make app names available alongside icons or through accessible labels. “5 apps will close” is supported by an app count. “5 apps have unsaved work” would require evidence from every app. If the only choice is to cancel and save, let Cancel immediately return to the work.

**11.** The source counts remaining windows at this stage. Three more windows could belong to Folio itself. Preserve access to the actual windows. “Shut down anyway” explains the override, and the sentence spells out the risk. Avoid making that option the default. Cancel shutdown stops the pending shutdown. It cannot restore windows that already closed.

**12.** This version covers the specific interactive authorization failure. The original “Someone else may still be logged in” sends someone looking for a cause the system has not established. The current Close-only flow leaves people without a way to finish the task. If a working authorization path is added, offer **Authorize shutdown** and explain whose credentials are needed. If the failure is unknown, use “The computer is still on.” and offer **View details** when diagnostics exist. Avoid promising the previous session is intact.

If a second session is independently confirmed **before** shutdown, use **Another user is signed in** and “Shutting down could cause them to lose unsaved work.” Offer **Cancel** and **Shut down anyway** only if policy permits an override. If an update is the blocker, say “Updates are installing. Wait for them to finish, then try again.” Different causes require different recovery.

### Row 4 · Clipboard, display and shortcuts

| # | Title | Supporting text | Choices |
|---|---|---|---|
| 13 | **Clear clipboard and history?** | “You won’t be able to paste the current item. This can’t be undone.” | Cancel · Clear all |
| 14 | **Keep these display settings?** | “1920 × 1080 · 60 Hz · 125% scale” then “Previous settings will be restored in 15 seconds.” | Revert · Keep settings |
| 15 | **Shortcut for Clipboard history** | “Press a key combination.” | Cancel · Save shortcut, unavailable until valid |
| 16 | **Shortcut for Clipboard history** | Show **Ctrl + Shift + J**. “Press another combination to change it.” | Cancel · Save shortcut |

**13.** The current clipboard goes too. Name the same scope in Settings. If there is no current item, omit the paste sentence. Avoid showing any copied content in the warning. Clearing the history makes no guarantee of secure erasure, deletion of original files or removal of copies in other apps. Avoid offering Undo if it would require retaining the private data the user asked to clear.

**14.** Display the changing number once. Remove the duplicate number in the monitor icon, or use that space for a display symbol. Name the display when several are attached. Keep the rollback explanation visible throughout. Revert and timeout must restore the same prior settings. If the timeout is adjustable, say so before the trial starts. A person who cannot see the new mode must be able to recover without clicking anything.

**15–16.** The fixture edits Clipboard history. That target is available even though the screenshot omits it. Avoid empty boxes suggesting exactly three keys are mandatory. After capture, expose the combination as one readable shortcut. If there is a collision, keep the title and captured keys. Add “Ctrl + Shift + J is already used for {other action}. Press another shortcut.” Disable Save until the conflict is resolved. Only offer Reassign if the OS can explain and perform that change.

## How much to say when something fails

**Give the shortest explanation that changes the next step.** Most field errors need one correction. A failed task may also need its outcome, a confirmed cause, what was preserved or lost, and an action. Include each part only when relevant. The most important fact after a failed save is often whether the work still exists.

| Evidence available | Visible message | Recovery |
|---|---|---|
| Known local account, confirmed mismatch | “Incorrect password. Try again.” | Label the account, clear the failed system password and return focus to the field. |
| Authentication service unavailable | “RyOS can’t verify your password right now.” | Allow cancellation. Offer retry when verification can run. Do not count a service outage as a bad password. |
| Authorization denied by policy | “This account can’t change the time zone.” | Offer another eligible account if supported. Otherwise explain the real route to an administrator. |
| Request expired before approval | “This request expired. Start the change again in Settings.” | Dismiss the stale request. Name Settings only for an identified Settings request. |
| Administrator launch could not start | “Couldn’t open {app} as administrator.” | Close and offer technical details if available. Re-entering a password cannot fix a missing program. |
| Network key rejected with reliable evidence | “Check the Wi-Fi password for Maple and try again.” | Keep the network and password field available for correction. |
| Connection timed out | “Maple didn’t respond in time.” | Let the person retry the connection or select another network. |
| Unknown connection failure | “Couldn’t connect to Maple.” | Offer Try again or return to the network list. Avoid highlighting the password as incorrect. |
| Save failed, draft verifiably still in memory | “Couldn’t save {file}. Your changes are still open.” | Offer Save as… when another destination can work. |
| The service might have completed an operation before losing contact | “RyOS couldn’t confirm whether the snapshot was created.” | Offer a way to check the destination before repeating the operation. |
| The person canceled | Usually no error message | Return to the previous task. If work already happened, state what remains changed. |

**Keep three levels of detail.**

- **Visible** — What happened, what is at risk, and what the person can do now. If a technical fact changes the decision, such as an unusual executable location, keep it visible.
- **View details** — A readable reason, relevant service or action ID, exact error code, time and safe diagnostic text. Offer Copy details only after showing what will be copied. Keep the panel usable by keyboard.
- **Local diagnostics** — Additional implementation context for troubleshooting. Exclude passwords, tokens, clipboard contents and sensitive arguments. Avoid raw process output in the headline or automatic sharing of logs.

The distinction between correctable input and a service problem comes from [GOV.UK’s error guidance](https://design-system.service.gov.uk/components/error-message/). [Microsoft’s error guidelines](https://learn.microsoft.com/en-us/windows/win32/debug/error-message-guidelines) recommend cause-specific messages and progressive disclosure. [W3C’s error suggestion guidance](https://www.w3.org/WAI/WCAG22/Understanding/error-suggestion.html) includes a security exception. For example, do not disclose which account exists in a public sign-in flow. An already identified local account can have a clear credential label.

## The permission prompt has a higher bar

Before collecting a credential, check whether the person can answer these questions.

| Question | Source of truth and presentation |
|---|---|
| Who initiated this? | Use a reliable app identity. A guessed parent process, icon or display name alone is insufficient proof. Be explicit when attribution is unknown. |
| What will happen, and to what? | Prefer a specific known operation and target. Preserve meaningful distinctions such as changing one network profile versus all profiles. |
| What access does it need? | Distinguish a single system operation from launching an entire app with elevated privileges. For technical commands, retain the exact execution account. |
| How long will access last? | Show meaningful persistence or reuse when the policy establishes it. Avoid promising “just once” from the fact that a prompt appeared once. |
| Whose password is required? | Use the selected authentication identity. “Your password”, “Root password” and “Password for {account}” mean different things. |
| What if I didn’t start this? | Let the person cancel without authenticating. If the prompt is unexpected, a useful instruction is “If you didn’t request this, cancel.” |

[Polkit’s authorization model](https://polkit.pages.freedesktop.org/polkit/polkit.8.html) distinguishes authentication by the session owner from authentication by an administrator and supports temporary retention of authorization. [The pkexec manual](https://polkit.pages.freedesktop.org/polkit/pkexec.1.html) explicitly warns against trusting the reported command line for security decisions. [The login manager’s interface](https://www.freedesktop.org/software/systemd/man/255/org.freedesktop.login1.html) documents several permissions related to power-off. An interactive authentication failure alone cannot identify another signed-in user.

Treat app names, paths, SSIDs and supplied descriptions as data. Keep them visually distinct from system instructions. Escape unsafe controls, isolate bidirectional text and prevent markup from creating extra instructions or buttons. Preserve legitimate non-Latin names. If critical text is incomplete or too long, provide a readable way to inspect it before approval. Never describe a truncated command as complete.

## Accessibility and translation

- Keep focus in a true modal dialog, support Escape for a safe exit and restore focus to the originating control when possible. A display trial should revert on dismissal. A shutdown waiting panel must allow access to apps. Avoid letting a held Enter key accept a new destructive prompt.
- Use persistent input labels and associate inline errors with their fields. Announce state changes without moving focus to a new dialog on every failed attempt. Give the countdown an accessible current value. Announce the initial deadline and important transitions, avoiding a spoken update every second.
- Convey failure with words and a visual cue in addition to color. Keep warning text readable in light and dark themes over the actual background. Preserve visible keyboard focus, including on the safe exit.
- Use complete localized messages with named values and locale-specific plural forms. Avoid extracting an English verb from a service sentence, appending an “s” or assembling translated fragments. Test long account names, mixed-direction paths, Unicode SSIDs and 0, 1, 2 and many items. Keep literal commands and identifiers separate from translated text.

These recommendations adapt [WAI dialog keyboard behavior](https://www.w3.org/WAI/ARIA/apg/patterns/dialog-modal/), [field instructions](https://www.w3.org/WAI/tutorials/forms/instructions/), [status messages](https://www.w3.org/WAI/WCAG22/Understanding/status-messages.html), [use of color](https://www.w3.org/WAI/WCAG22/Understanding/use-of-color.html) and [adjustable timing](https://www.w3.org/WAI/WCAG22/Understanding/timing-adjustable.html) to a desktop shell. Native accessibility still requires testing with assistive technology. Keep automatic rollback for a potentially unreadable display mode and explore a longer selectable trial before activation.

## Engineering handoff

Read-only observations from the RyOS screenshot worktree, based on `a5cee98` with local edits. Paths below are relative to `ryokenstein/ryo-style/glow/src/`. They identify places to investigate in the receiving branch. Some button labels and fallback strings already differ from the supplied image.

| Priority | Where to look | Change and first regression check |
|---|---|---|
| 1 | `question.zig` · `withPassword`, password drawing and error overlay | Separate the task header, persistent field label and validation line. Verify the request and account remain legible with a populated field, failure and cooldown. |
| 1 | `polkit.zig` · `Talk`, `admin.zig` · `step`, `app.zig` · `joined` and `Ask.refused` | Separate transport failure, helper failure, denial, invalid credential and unknown result. A helper closing its pipe, an app failing to launch and a Wi-Fi timeout must never produce a confirmed password mismatch. |
| 1 | `polkit_words.zig` · `known`, `say`, `task`, `program` | Map reliable action IDs to complete localized messages. Review broad prefixes and fallback parsing. Test unfamiliar policies, localized descriptions, missing requester, different authentication accounts and a long command with meaningful trailing arguments. |
| 1 | `end.zig` · `question`, `card`, `reason` | Count apps before shutdown and windows while waiting. Test four windows from one app. Separate an authorization challenge from confirmed multiple sessions. Keep raw diagnostics behind details. |
| 1 | `clip.zig` · `clear`, `chosen`, Settings clipboard action | Warn about the active clipboard and history. Test an active item with empty history, populated history, Cancel preserving both and a failed clear. Avoid reporting success before completion. |
| 2 | `settings/state.zig` · `counted`, `bound`, `settings/pages.zig` · `shortcuts` | Use one display countdown. Keep the shortcut action visible during capture, conflict and success. Confirm title, keycaps and instruction can coexist. |
| 2 | `question.zig` · `short`, `linesOf`, button layout | The reviewed component uses a 372-unit width and shortens some names by byte count. Test similar long names with different endings, larger text and translated buttons. Avoid cutting off the distinguishing part of a name or the consequence. |

### Shell call paths

**Scope of the follow-up review.** I traced the screenshot producer in the RyOS `questions` worktree and inspected user-facing code in all seven app directories on RyOS `main`. Both were based on `a5cee98` with local edits, including ongoing work in Folio. The paths and line numbers below are navigation aids for those snapshots. This was a targeted review of dialogs, errors and recovery, rather than a census of every string or a live desktop test.

**Start in RyOS.** The panel builds a `Question` in `question.zig`. Settings builds its own in `settings/view.zig:1030–1066` and calls the same `withPassword`, `height` and `view`. The apps have their own workflows. Changing the panel's title generator alone would miss Settings and all seven apps. Keep operation names, diagnoses and recovery decisions with the RyOS component that knows the outcome. ZUI can provide reusable layout, input and focus behavior if several consumers need it.

#### 1. Preserve the reason for failure

| Path | What happens today | What to change |
|---|---|---|
| `job.zig:23–61` → callers | A failed start returns false. Once running, completion exposes success or failure and captured output. The exit status is reduced to a Boolean. | Keep failed start, process termination and exit status distinct. Let each caller classify the result it understands. Use an unknown failure when there is insufficient evidence. |
| `settings/state.zig:1236–1293` → `askSecret` | Changing time zone or device name first runs a noninteractive command. Any failure can trigger a password request. Any failure on the privileged attempt calls `refused`. | Ask for credentials only on a confirmed authorization challenge. A missing executable, invalid value or unavailable service should return to the row with a task error. Re-read the actual setting on failure. The local flow has `s.want`, so it can name the requested zone or device name if complete. |
| `admin.zig:53–84` → `app.zig:153–166` | Launch setup failure and lack of the expected success signal both reach `refused`. Five non-Wi-Fi refusals trigger a ten-second wait. | Separate inability to start the helper from an unconfirmed result. Use “Couldn’t open {app} as administrator.” for a launch failure. Avoid counting a known launch failure as a bad password. Keep security throttling independent of how the failure is described. |
| `polkit.zig:233–248, 448–477` → `question.zig:400–411` | Helper startup failure, a closed pipe, protocol failure and a rejection can all reach the same wrong-password header. | Treat transport problems as service failures. For an ambiguous rejection say “Couldn’t verify your password.” Reserve “Incorrect password” for confirmed mismatches. Keep the original action and account visible even when a helper supplies additional text. |
| `internet.zig:183–219` → `app.zig:761–772` and `settings/state.zig:1294–1309` | The first password prompt uses output fragments such as `ecret` and `assword`. Once the entry form is open, a failed connection in either surface can mark the password wrong. Settings receives only the name and success flag. A failed job start can also leave the join without a completion event. | Deliver one result to both surfaces, associated with the right attempt. Distinguish credentials required, confirmed rejection, timeout, unavailable network, failed start, cancellation and unknown failure. Always leave “Connecting…” on a terminal result. Use “Couldn’t connect to {network}” for an unknown cause. |
| `end.zig:129–207, 246–252` | An interactive authentication failure becomes a guess about another session. Unrecognized failures may show raw output. | Classify known errors, offer a real authorization route when available and keep raw diagnostics in details. Count windows accurately while waiting. |

**Suggested boundary.** The operation reports a result and any facts it can verify. The dialog chooses a title, visible consequence, optional field correction, recovery action and safe default. The renderer displays these fields without interpreting error output. A failure on one attempt must never update the next request. Do not add secrets to the result.

#### 2. Share presentation while preserving task state

- **Credentials.** In `question.zig:123–145, 253–310`, reserve a separate space for a persistent label and correction. Measure each area with the same rules used to draw it. Keep the button positions stable through failure when space permits. The existing error overlay obscures the header. Both Settings and the panel use this renderer.
- **Shortcuts.** In `settings/state.zig:922, 1212–1230`, keep the selected action from `settings/pages.zig:285–291` in the title. Today the key combination and explanatory copy share `words`. Give the keycaps their own value so conflicts can appear beside them. Change `settings/view.zig:1047–1054` and the key layout in `question.zig` together.
- **Clipboard and display.** Change the entry label in `settings/pages.zig:639` as well as the prompt at `settings/state.zig:918`. The count of history entries alone cannot prove the current clipboard is empty. For the display trial, choose one location for the number in `settings/view.zig:1035–1038` and `settings/state.zig:1088–1115`. Preserve the timeout path at line 714 and the rollback at lines 1144–1159.
- **Naming across entry points.** Pair “Open as administrator” in `app.zig:613` with the question in `question.zig:384`. Pair “Restore default shortcuts” in `settings/pages.zig:665` with “Restore default shortcuts?” and “This replaces your custom shortcuts.” in `settings/state.zig:923`. For window positions, use “Forget all saved window positions?” and “Forget positions” at `settings/state.zig:796`.
- **Persistent problems.** At `settings/state.zig:804, 809, 1161`, replace “It couldn’t be written down” and “They couldn’t be forgotten” with “Couldn’t save the default app for {type}”, “Couldn’t change whether {app} starts at sign-in” and “Couldn’t clear saved window positions”. Keep the failed row identifiable and show its actual value. The shared `say` message expires after 2.7 seconds, which is easy to miss.
- **Notifications.** At `notify_view.zig:153–165`, the body can be hidden by preference. The banner title gets two lines. Ensure a shell-generated title carries the outcome without private data. Preserve the distinction in `shot.zig:136–143` between failure to capture, failure to save and a screenshot still available to paste. Keep third-party content separate from shell-authored copy.

#### 3. Make the safe choice reachable by keyboard

Use a deliberate initial choice for each dialog. Enter should activate the visible focused action. When no action is selected, do not treat that as agreement to an irreversible operation. Keep Escape, Tab, reverse Tab, keypad Enter and pointer behavior consistent. Do not apply a blanket Cancel default to ordinary credential entry or saving a valid shortcut.

| Location | Current behavior | Desired first test |
|---|---|---|
| Settings `settings/state.zig:1120–1129`, `settings/hands.zig:277–304` | Opening clears focus. Enter accepts a ready dialog unless No is focused. | Open Clear clipboard, Forget positions or Reset shortcuts. A fresh Enter with no deliberate selection leaves data intact. Selecting the action explicitly still works. |
| Panel `app.zig:104, 497–510`, `hands.zig:116–134` | A new power question starts with no selection. Enter proceeds unless No is selected. | Decide the initial choice explicitly for shutdown, restart and logout. Test blocked shutdown separately. Keep the waiting panel from forcing shutdown on a timer. |
| Buzz `app.zig:975–999, 1081, 1121, 1440–1445` | Enter invokes answer zero. That can mean Delete, Empty trash, Replace or Keep both. | Make Cancel the initial choice for permanent deletion and replacement. Preserve Keep both as a safe option in the three-choice conflict flow. |
| Folio `App.zig:954–956, 1142` | A changed-on-disk conflict starts on Cancel. A failed safe save starts on Save anyway. | Retain the conflict behavior. For failed safe saves, select Cancel or Export copy until the user explicitly chooses the risky write. |
| Watchtower `over.zig:334`, `app.zig:1276–1281`, `main.zig:150–165` | A pointer confirmation waits 400 ms. A fresh Enter can confirm immediately. Repeated Enter is filtered. | Opening Force stop and pressing Enter should not terminate a process without deliberate confirmation. Test keyboard selection and pointer confirmation on the same prompt. |

### Seven apps

Paths here are relative to `apps/{app}/src/` in RyOS. The goal is to reuse good behavior as well as fix mistakes.

| App | Evidence and proposed handling |
|---|---|
| **Buzz** | `app.zig:975–999, 1121–1129, 1205–1228`. Replace “Delete it for good?” with “Permanently delete {name}?” or a count. Make clear when a choice affects several conflicts. On partial success, report completed and failed counts separately where known. Keep Undo for reversible moves to Trash. |
| **Folio** | `App.zig:97–104, 1071–1100`, `files.zig:950–980`, `core/disk.zig:18–27`. Replace “Save mine” and “Load theirs” with “Overwrite on disk” and “Reload from disk”. Keep the existing Undo hint after reloading. Explain the specific risk before Save anyway. For hard links, the write affects every linked name. For quota or storage exhaustion, offer Export copy and avoid diagnosing a full disk from a quota limit. |
| **Watchtower** | `over.zig:301–347`, `main.zig:221–236`, `services.zig:223–235`. “Force stop {app}?” with “Unsaved changes may be lost.” The stop loop records whether any signal was sent. Track missing targets, refused requests and partial completion separately before reporting that Linux denied a request. A sent signal alone cannot establish that the app has exited. |
| **Tally** | `screen.zig:392–394, 1914–1977, 2022–2043`, `history.zig:245–265`. Keep the reversible History cleared message. A failed persistence attempt can currently be invisible in the UI. When writing a cleared history fails, say “History cleared for now. Previous entries may return when you reopen Tally.” Preserve Undo and offer a way to retry saving. |
| **Scout** | `main.zig:231, 279`, `view.zig:219–224`, `app.zig:107`. Keep the error in the search surface. Replace “This couldn’t be opened” with “Couldn’t open {result}” or “Couldn’t start {app}”. Preserve the query so another result can be chosen. Keep first-index failure distinct from zero matches. |
| **Glance** | `main.zig:583–600`. Keep the existing distinction among unreadable files, unsupported formats, missing decoders and insufficient memory. Replace “Not a picture glance knows” with “Glance doesn’t support this image format.” Avoid declaring a file damaged on a generic decode failure. Give recovery hints only when the relevant control is available. |
| **Noon** | `view.zig:54–65`, `state.zig:471–489`, `alarms.zig:119–122`. Keep the persistent save warning that explains the risk to alarms. Use this pattern for failed Settings writes. Explain that unreadable data was set aside separately from a failed new save, and give the actual folder or a working way to open it. |

### Tests to change

I ran the following existing tests in the screenshot worktree from `ryokenstein/ryo-style/glow` with Zig 0.17.1. **15 tests passed across the panel and Settings test executables.** This checks the baseline. No production code was changed. The seven app reviews were static.

```sh
zig build test -j3 --summary all \
  -Dtest-filter="a display is only" -Dtest-filter="the clipboard: every" \
  -Dtest-filter="a shortcut of" -Dtest-filter="the network: a password" \
  -Dtest-filter="restart: asked" -Dtest-filter="five wrong passwords" \
  -Dtest-filter="only what holds up" -Dtest-filter="polkit asks for a password" \
  -Dtest-filter="what was copied outlives"
```

Some passing tests encode the behavior being reviewed. Update them with the implementation.

1. `settings/tests.zig:341–366` currently accepts clipboard clearing with Enter. Test the initial safe choice, explicit confirmation and cancellation separately.
2. `settings/tests.zig:721–761` supplies a generic failed join and expects the wrong-password state. Send an explicit rejection for that case and add timeout, failed start, cancellation and late-result cases in both UIs.
3. `end.zig:255–269` currently expects the other-user explanation for an authentication challenge. Test the challenge and a separately verified second session independently.
4. `scenes.zig:1467, 1547` covers restart and cooldown. Add assertions that the original requester, action and credential label survive correction, and that the countdown ending cannot submit the form.
5. For each app with a destructive default, exercise its real key handler with a fake backend. Assert the operation was never dispatched on initial Enter, Escape or repeat, then explicitly select the consequential action and verify exactly one dispatch.

### Test understanding before shipping

Use the current fixtures in `scenes.zig` and `settings/scenes.zig` for repeatable states. With people who use graphical apps and people who use the terminal, show the old or proposed version first in alternating order. Give them a task and let them decide without coaching. Ask what they expect before revealing the outcome.

| Scenario | Ask | Evidence that the copy worked |
|---|---|---|
| Requested time-zone change, then failure | “What are you trying to do? Which password belongs here?” | The person can name both after the error appears. |
| Unexpected privileged request | “What would this allow? What would you do next?” | They recognize missing information and can decline without entering a secret. |
| Clipboard contains one newly copied item | “What could you paste after this?” | They predict loss of the current item as well as history. |
| Several Folio windows are open | “How would you save your work? What if you continue now?” | They can reach the app and understand the risk of forcing shutdown. |
| New display mode | “What happens if you do nothing?” | They expect the prior settings to return automatically. |
| Shortcut captured or conflicting | “What will these keys do? How would you change them?” | They identify the target and can recover from a conflict. |

Record incorrect predictions, accidental approvals, successful recovery, repeated attempts and requests for help. Review failures individually before optimizing time or click count. No usability results are claimed here.
