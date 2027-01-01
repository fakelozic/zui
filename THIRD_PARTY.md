# Third-party code and data

zui is MIT-licensed (see `LICENSE`). A few parts come from other projects under their own
licences. Each is listed here with where it lives in this repository and what was changed.

## font-rs rasteriser (Apache License 2.0)

- **Where:** `src/draw/raster.zig` (`Raster.line` and `Raster.finish`).
- **From:** font-rs, <https://github.com/raphlinus/font-rs>, files `src/raster.rs` and
  `src/accumulate.rs`, reached by way of earlier Zig ports.
- **Copyright:** Copyright 2015 Google Inc. All rights reserved. (`raster.rs`; `accumulate.rs`
  is 2018.)
- **Licence:** Apache License, Version 2.0. The full text is at the end of this file.
- **Changes** (also listed at the top of `src/draw/raster.zig`):
  - ported from Rust to Zig;
  - the accumulation row is two cells wider, so lines at the right edge never index out of range;
  - an out-of-range cell is skipped without also skipping the rest of the row;
  - area left of the buffer is added to its first column, so a shape cut by the left edge still
    covers the right pixels;
  - non-finite and very large coordinates are refused or clamped, for damaged fonts;
  - cubic curve flattening added next to the quadratic one, and both cut curves finer.

## Wayland protocol files (MIT, and the older MIT-style licence of wlroots)

- **Where:** `protocols/*.xml` (14 files), which zui's bindings are made from,
  `src/wl/testing/fixtures/*.xml` (3 files) for tests, and the unchanged
  `tools/measure/presentation-time.xml` for the measurement executable only.
- **From:** Wayland (`wayland.xml`), wayland-protocols (`xdg-shell`, `xdg-output`, `xdg-decoration`, `xdg-activation`, `xdg-foreign`,
  `primary-selection`, `linux-dmabuf`, `viewporter`, `fractional-scale`, `cursor-shape`, `ext-session-lock`, `ext-background-effect`, `presentation-time`), wlr-protocols
  (`wlr-layer-shell`, `wlr-foreign-toplevel-management`, `wlr-virtual-pointer`) and wlroots (`virtual-keyboard`).
- **Copyright and licence:** in each file, in its `<copyright>` element. Keep it when you copy one.

## Inter fonts (SIL Open Font License 1.1)

- **Where:** `assets/fonts/Inter-Medium.ttf`, `assets/fonts/Inter-Bold.ttf` and
  `assets/fonts/InterVariable.ttf`. `zui.ui.fonts` offers them, and a program holds only the ones
  it uses: Medium and Bold when `zui.run` is given no fonts, InterVariable when the app names it.
- **From:** Inter by Rasmus Andersson, <https://github.com/rsms/inter>, release 4.1, unchanged (the
  files call themselves "Version 4.001").
  InterVariable.ttf is `docs/font-files/InterVariable.ttf` of the tag `v4.1` (879,708 bytes,
  SHA-256 `4989b125924991b90d05b2d16e0e388c48f7d5bb8b30539bbf9c755278d0ccaf`).
- **Copyright:** Copyright (c) 2016 The Inter Project Authors.
- **Licence:** SIL Open Font License, Version 1.1. The full text is in
  `assets/fonts/OFL-Inter.txt`, next to the fonts.

## Noto Color Emoji, for tests only (SIL Open Font License 1.1)

- **Where:** `src/text/testing/NotoEmoji-subset.ttf`, which zui's tests draw from. No app holds it:
  apps use the emoji font of the system they run on.
- **From:** Noto Color Emoji, <https://github.com/googlefonts/noto-emoji>, version 2.057, file
  `Noto-COLRv1.ttf` as Fedora's `google-noto-color-emoji-fonts` package ships it.
- **Copyright:** Copyright 2013 Google LLC (the licence), Copyright 2022 Google Inc. (the font).
- **Licence:** SIL Open Font License, Version 1.1. The full text is in
  `src/text/testing/OFL-NotoEmoji.txt`, next to the font.
- **Changes:** only some 60 characters are left in it and the family has another name.
  `src/text/testing/emoji_fonts.py` makes it, and beside it `ColorPaints.ttf`, which is zui's own.

## Noto Sans CJK and Noto Sans Thai, for tests only (SIL Open Font License 1.1)

- **Where:** `src/text/testing/NotoHan-subset.otf`, `NotoHanStatic-subset.otf` and `NotoThai-subset.ttf`, which
  zui's tests draw from. No app holds them: apps use the fonts of the system they run on.
- **From:** Noto Sans CJK, <https://github.com/notofonts/noto-cjk>, version 2.004, file `NotoSansCJK-VF.ttc`; and
  Noto Sans Thai, <https://github.com/notofonts/thai>, file `NotoSansThai[wght].ttf`; both as Fedora ships them.
- **Copyright:** © 2014-2021 Adobe (<http://www.adobe.com/>), with Reserved Font Name 'Source' (CJK). Copyright 2022
  The Noto Project Authors (Thai).
- **Licence:** SIL Open Font License, Version 1.1. The full text is in `src/text/testing/OFL-NotoEmoji.txt`, next to
  the fonts, and holds for them too.
- **Changes:** only some 40 and some 10 characters are left in them, and the static one has a single weight.
  `src/text/testing/other_fonts.py` makes them, and beside them `CffSteps.otf`, which is zui's own.

## Noto Sans Arabic, Hebrew and Devanagari, for tests only (SIL Open Font License 1.1)

- **Where:** `src/text/testing/NotoArabic-subset.ttf`, `NotoHebrew-subset.ttf` and `NotoDevanagari-subset.ttf`, which zui's
  tests lay words out with. No app holds them.
- **From:** Noto Sans Arabic, <https://github.com/notofonts/arabic>, Noto Sans Hebrew, <https://github.com/notofonts/hebrew>, and
  Noto Sans Devanagari, <https://github.com/notofonts/devanagari>, as Fedora ships them.
- **Copyright:** The Noto Project Authors; each font's own line is in its file.
- **Licence:** SIL Open Font License, Version 1.1. The full text is in `src/text/testing/OFL-NotoEmoji.txt`, next to
  the fonts, and holds for them too.
- **Changes:** only the letters of a few words are left in them, and only the Arabic one has weights.
  `src/text/testing/joined_fonts.py` makes them.

## Unicode Character Database (Unicode License V3)

- **Where:** `src/text/unicode_tables.zig` and `src/text/bidi_tables.zig` (tables made from the data) and
  `src/text/testing/GraphemeBreakTest.txt` (unchanged).
- **From:** the Unicode Character Database 18.0.0, <https://www.unicode.org/Public/18.0.0/ucd/>:
  `auxiliary/GraphemeBreakProperty.txt`, `emoji/emoji-data.txt`, `DerivedCoreProperties.txt`,
  `DerivedNormalizationProps.txt`, `UnicodeData.txt` and `auxiliary/GraphemeBreakTest.txt`, as
  Fedora's `unicode-ucd` 18.0.0 package ships them.
- **Copyright:** Copyright © 1991-2026 Unicode, Inc.
- **Licence:** Unicode License V3. The full text is at the end of this file.
- **Changes:** the tables keep only what zui's layout needs (grapheme cluster classes, default
  ignorable characters, compositions with a mark from U+0300 to U+036F, and which characters are
  emoji), in Zig.
  `src/text/testing/unicode.py` and `bidi.py` make them. The first checks them and the test file with `--check`.

## Ideas used, no code copied

Whoever takes an idea from another project adds a line here, in the same change.

- **Whole characters in text layout** (`src/text/unicode.zig`, `src/text/layout.zig`): cutting text
  only between grapheme clusters and never drawing default ignorable characters follow Ghostty,
  <https://github.com/ghostty-org/ghostty> (MIT). zui's code is its own, written from UAX #29.

- **Which characters are emoji, and how big** (`src/text/emoji.zig`): the rules are Unicode's UTS #51;
  reading them in one pass over the text follows Pango's scanner, drawing a sequence the font lacks as
  its parts follows HarfBuzz, and the size follows Skia and Pango.
- **Colour glyphs** (`src/text/colr.zig`) are written from the OpenType specification of `COLR` and the
  W3C's Compositing and Blending; Skia's FreeType port was read for how it treats gradients whose
  ends fall outside their stops.

- **Analytic box shadows** (`src/draw/canvas.zig`, `Canvas.shadow`): the idea of blurring a
  rounded box with the error function across rows and a few summed steps down them is Evan
  Wallace's, from "Fast Rounded Rectangle Shadows" (2016). zui's code is its own and adds
  superellipse corners.
- **The error function** (`src/draw/canvas.zig`, `erf`): formula 7.1.26 from Abramowitz and
  Stegun, *Handbook of Mathematical Functions* (1964), a public-domain US government work.
- **Letters on the pixel grid** (`src/text/grid.zig`): the heights are those of FreeType's light hinting. How bold text
  is by default (`src/draw/canvas.zig`) was measured beside Chromium on Linux.
- **Shortcuts follow the letter on the key** (`src/input/event.zig`, `src/input/keys.zig`), as in GTK, Qt and Chromium.
- **Accents typed in two steps** (`src/input/compose.zig`) go as in GTK and Ghostty.
- **A hidden window gives its buffers back** (`src/surface/shm.zig`), after Ghostty.
- **Leaving out whole groups that can't touch** when things change their order (`src/draw/damage.zig`), and sleeping through
  an animation that only waits (`src/motion/track.zig`), after BamboUI, <https://github.com/Scrakk-Team/bamboui>.
- **An undo tree instead of a line** (`docs/concepts/undo.md`): what was undone stays, as in Vim.

---

## Apache License, Version 2.0


                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright [yyyy] [name of copyright owner]

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.

---

## Unicode License V3

UNICODE LICENSE V3

COPYRIGHT AND PERMISSION NOTICE

Copyright © 1991-2026 Unicode, Inc.

NOTICE TO USER: Carefully read the following legal agreement. BY
DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.

Permission is hereby granted, free of charge, to any person obtaining a
copy of data files and any associated documentation (the "Data Files") or
software and any associated documentation (the "Software") to deal in the
Data Files or Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, and/or sell
copies of the Data Files or Software, and to permit persons to whom the
Data Files or Software are furnished to do so, provided that either (a)
this copyright and permission notice appear with all copies of the Data
Files or Software, or (b) this copyright and permission notice appear in
associated Documentation.

THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
THIRD PARTY RIGHTS.

IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
FILES OR SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall
not be used in advertising or otherwise to promote the sale, use or other
dealings in these Data Files or Software without prior written
authorization of the copyright holder.
