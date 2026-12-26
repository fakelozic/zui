# Digital color across displays

24 December 2026 · Independent research for desktop interfaces, apps and games

**Design for the BenQ first. Check the result on the Mac.** A successful palette keeps the same reading order, visible controls and recognizable states on both screens. A wider gamut can enrich an illustration. It should never be necessary to see which button is selected.

The specific BenQ model, connection, picture mode, room lighting, Mac model and profiles are unknown. The calculations below are reproducible SDR examples. Neither physical screen was measured. Recommendations are design judgments, with sources linked where evidence or standards inform them.

## 1. What brightness 57 means

Keep 57 as a comfortable starting point. A brightness slider is a device control. Its position does not tell us the white luminance in cd/m² (nits), the color error, or even what fraction of maximum light the panel emits. On many LCDs it adjusts the backlight. An OS software dimmer may instead change the signal. Those produce different results.

Separate four things that people describe as “washed out”.

| Observation | What to check first | Why |
|---|---|---|
| Blacks look gray everywhere and whites look dull, even in a dim room | If using HDMI, check the output range at both ends. | Limited-range RGB sent to a full-range input lifts black and lowers white. The reverse mismatch clips shadow and highlight detail. [BenQ’s HDMI troubleshooting](https://www.benq.com/en-hk/business/support/faqs/application/monitor-b2bfaq-k-00071.html) recommends matching the two settings. |
| Blacks look lighter near corners and change as you move | Sit centered, change viewing distance and inspect a dark field at a comfortable brightness. | Angle-dependent IPS glow and fixed backlight nonuniformity can look similar. A screenshot cannot record either. [RTINGS black uniformity tests](https://www.rtings.com/monitor/tests/picture-quality/black-uniformity) |
| Dark surfaces merge mainly during the day | Move a reflected window or lamp out of the viewing angle. Compare in the same room again. | Reflected light raises the apparent black floor. Lowering brightness further can make the room dominate the image. [RTINGS ambient light measurements](https://www.rtings.com/monitor/tests/picture-quality/ambient-black-level-raise) |
| Whites feel harsh, midtones look pale, or colors change when a bright window opens | Check adaptive brightness, dynamic contrast, picture preset, HDR mode and operating-system SDR balance. | Different controls can affect the backlight, tone curve or white point. [BenQ adaptive modes](https://www.benq.com/en-us/support/faq/0122001.html) and [Microsoft’s SDR/HDR troubleshooting](https://support.microsoft.com/en-us/windows/hardware/display-graphics/hdr-settings-in-windows) |

**Why turning brightness down can help in one room and hurt in another.** Imagine a uniformly backlit LCD without local dimming, white at 120 nits and black at 0.12 nits. Its native contrast is 1000:1. If both double at a higher setting, the ratio stays 1000:1 while the black emits twice as much light. In a dark room that brighter black can be conspicuous. Now add a hypothetical uniform 3 nits of reflection. The lower setting gives (120 + 3) / (0.12 + 3) ≈ 39:1, the higher setting ≈ 75:1. This simplified physical model explains why “always lower the brightness” fails. These are illustrative physical ratios, separate from the software contrast calculations below. [How native contrast is measured](https://www.rtings.com/monitor/tests/picture-quality/contrast-ratio)

**Where a budget display can expose fragile design.** Apply that same simplified model to the dark surface `#161B24` and raised card `#222B39` used later. For each color, take the sRGB relative luminance Y and compute emitted light as 0.12 + 119.88 × Y in nits. The physical ratio between the two surfaces falls from 2.08:1 to 1.35:1 after adding the same 3 nits to both. A near-black pair, `#050505` and `#111111`, falls from 2.62:1 to 1.15:1. The pair with the stronger separation in darkness becomes the weaker one in the bright-room model. This is one reason I would keep an essential dark-theme boundary out of the deepest shadows. The assumed display is illustrative. Actual reflections and panel behavior will vary.

### A repeatable check with the two screens

1. **Make a baseline.** Allow about 15 minutes to warm up. Use the normal room, native resolution and normal viewing angle. Record the preset, brightness and connection. Use SDR for the first pass. On the BenQ try a neutral Standard or sRGB preset if available. Leave contrast near its factory setting unless a ramp shows clipping. Temporarily disable dynamic contrast, brightness intelligence and blue-light filters if present. [ICC display calibration](https://www.color.org/displaycalibration/)
2. **Keep the correct profile for each display.** On the Mac use the display’s appropriate factory or measured profile. Temporarily disable True Tone, Night Shift and automatic brightness for a controlled comparison where available. [Apple display settings](https://support.apple.com/en-ie/guide/mac-help/mh40768/27/mac/27) and [True Tone](https://support.apple.com/en-ie/102147)
3. **Compare the same tagged sRGB file in a color-managed viewer.** Include grayscale ramps, faces, saturated colors, small labels, selected rows and one frosted toolbar. Match the apparent brightness of a large neutral white area approximately, without trying to make individual colors match by eye. Test at the intended UI size on each screen. Different scaling and pixel density can change apparent weight.
4. **Separate the panel from the software.** If possible, drive both screens from the Mac, then show the same file on the BenQ from the usual computer. If the BenQ changes with the source, check the input, range, HDR and profile path before altering the palette. Also compare the same image in two apps on one screen. A screenshot can help find different rendered values if its color profile is respected.
5. **Return to real conditions.** Restore everyday settings, including 57 if comfortable. Repeat during the day and evening, at normal distance and slightly off axis. Keep the Mac’s everyday adaptive mode as another check. Record what disappeared or changed meaning. A problem confined to one preset deserves a display check before a global redesign.

A visual check can reveal clipping, difficult text and lost structure. A measurement instrument such as a colorimeter can quantify luminance and characterize an unknown panel. Calibration adjusts a display toward a target. Profiling describes how it behaves. Color management uses the description to transform content. A calibrated display can still have a limited gamut or poor black uniformity.

## 2. Why identical pixels look different

Think of four stages. A design specifies a color in a color space. The renderer mixes it with other layers. The display emits light into a room. Vision interprets that light relative to a scene. Each stage can change the result independently. [CIE definition of perceived color](https://cie.co.at/eilv/198) and [CIECAM16](https://cie.co.at/publications/cie-2016-colour-appearance-model-colour-management-systems-ciecam16)

| Effect | What to look for | Design consequence |
|---|---|---|
| Simultaneous lightness contrast | The same opaque middle gray often looks lighter on charcoal and darker on near-white. | Compare a selected row inside the actual list. A palette sheet loses the surrounding context. [Brightness induction research](https://pubmed.ncbi.nlm.nih.gov/3413989/) |
| Chromatic induction | A neutral gray on a strongly orange field may appear cooler. A blue surround may make the same gray look warmer. | Before tinting the gray to compensate, change the surrounding area or insert a neutral margin. The direction and size of the shift depend on the pattern. [Chromatic induction experiments](https://pubmed.ncbi.nlm.nih.gov/14992830/) |
| Surround variation | Even when the average surround stays fixed, a vivid, multicolored surround can make a target look less colorful. | The same accent can feel rich in Settings and weak over album art. Reduce competing color near the control before increasing saturation. [Brown and MacLeod](https://pubmed.ncbi.nlm.nih.gov/9382808/) |
| Assimilation and spatial scale | At fine scales, surrounding detail can pull apparent color toward its neighbors. Very small patterns may also be physically mixed by resizing and antialiasing. | Test the actual 1-pixel line, icon and font weight. A large swatch cannot predict a thin stroke. [Contrast and assimilation](https://pubmed.ncbi.nlm.nih.gov/3413989/) |
| Interpretation of light and shadow | The brain may assign different surface lightness to identical pixels if one appears to be under a shadow. | A shadow can communicate elevation even without a large fill difference. Keep required edges independently visible. [Adelson’s checker shadow demonstration](https://persci.mit.edu/gallery/checkershadow) |
| Colorfulness and brightness | In experiments with self-luminous stimuli, increasing saturation could increase perceived brightness at fixed luminance. | A saturated badge can dominate a calmer label even when their measured luminances match. Check visual weight separately from readability. [Helmholtz–Kohlrausch effect](https://pubmed.ncbi.nlm.nih.gov/24323112/) |

**Adaptation over time.** After looking at a warm display, the other screen can initially look cooler. Let your eyes settle on a neutral field before deciding which one to adjust. Avoid correcting every screen by eye in rapid succession. The [ICC calibration guide](https://www.color.org/displaycalibration/) discusses viewing conditions and adaptation.

**A useful diagnostic.** Hold the center color constant and change only the surround. If the final center pixels are identical and the appearance changes, investigate perception and display behavior. If those pixels change, first trace alpha, filters, color conversions and state overlays. Both effects can happen together on glass.

## 3. From digital values to predictable color

- **Hue** identifies a family such as blue or orange. **Chroma** describes distance from a neutral in a chosen model. **Lightness** describes how light a color appears relative to a reference. **Luminance** is a measure of light weighted by visual sensitivity. Saturation, chroma, lightness and physical brightness are distinct.
- **Use tagged sRGB as the SDR baseline.** sRGB specifies primaries, a D65 white point and a nonlinear transfer curve. Its reference white of 80 cd/m² describes a reference condition. Choose a comfortable luminance for your room. [ICC sRGB registry](https://registry.color.org/rgb-registry/srgb)
- **A wider gamut and higher dynamic range solve different problems.** Display P3 can represent colors outside sRGB. HDR extends the luminance range. Neither guarantees accurate rendering. Design essential controls within sRGB and use optional wider colors for content or embellishment. Preserve embedded image profiles. Convert colors when changing spaces. Assigning another profile to unchanged numbers can change their appearance. [Apple ColorSync](https://developer.apple.com/documentation/colorsync), [Adobe profile handling](https://helpx.adobe.com/photoshop/desktop/adjust-color/color-profiles/change-a-documents-color-profile.html) and [Wayland color management](https://wayland.freedesktop.org/docs/book/Color.html)
- **Choose the working space by task.** OKLCH is useful for adjusting palette lightness and chroma separately. Oklab is useful for perceptually smooth gradients. Linear-light RGB suits light averaging and physically motivated filtering. Match the platform’s actual blend space when predicting the final result. A hex midpoint and a light midpoint can differ greatly. [CSS Color 4](https://www.w3.org/TR/css-color-4/)
- **Check the destination.** Highly saturated colors at some lightnesses fall outside sRGB. Reducing chroma while approximately preserving hue and lightness is a useful starting point. Recheck after gamut mapping and 8-bit rounding. Hard clipping can flatten several intended states into one. OKLCH lightness alone cannot guarantee a contrast ratio.

A simple warning about HSL. Pure red, green and blue all have 50% HSL lightness. Against white, their sRGB contrast ratios are 4.00:1, 1.37:1 and 8.59:1 respectively. Using the same HSL lightness for all three gives radically different text readability.

## 4. Building a palette people like and can use

### Two colors

First decide whether the pair should **belong together**, **separate two things**, or **make one thing stand out**. These are different judgments. In [Schloss and Palmer’s color-pair experiments](https://palmerlab.berkeley.edu/pdf/Schloss%26Palmer%282011%29.pdf), similar hues tended to improve whole-pair harmony. Preference for the foreground color could increase when its hue contrasted with the background. Lightness contrast also mattered for pair preference. The experiments used particular stimuli and observers. They do not establish a universal “best” hue pair.

- **Quiet pair.** Start with one hue family and separate surfaces from text by lightness. A deep blue-gray on slightly cool white can feel coordinated while remaining easy to read.
- **Related pair.** Blue and teal can suggest a family. Give one more chroma or a larger area. Use labels or shape if they represent different states.
- **Opposing pair.** Blue and orange can distinguish a focal point from a field. Keep one quieter or smaller. Two large, equally vivid regions with similar luminance can compete at the edge.
- **Very small area.** Let the icon or line have more contrast than a nearby decorative wash. It is often better to increase its width or add a neutral keyline than to push the hue toward maximum saturation.

### Three colors

A base, readable foreground and one accent already make a complete three-color interface. When someone asks for *three hues*, try a related pair and a small contrasting accent, such as blue navigation, teal data and amber exceptions. For a strict triad, start 120° apart in a named hue space and adjust each lightness and chroma independently. A geometric relationship only supplies candidates.

Check A–B, A–C and B–C where they actually touch. Research on [three-color harmony](https://onlinelibrary.wiley.com/doi/10.1002/col.20624) found useful predictive value in combining pair judgments for color wheels and interiors. An interface also has tasks. A weak pair at the exact location of a warning cannot be rescued by averaging it with two good pairs.

**Worked example.** Blue `#005CC8` and amber `#905500` each read well on `#F7F8FA`, at 5.87:1 and 5.67:1. Their mutual contrast is only **1.04:1**. In luminance-preserving grayscale they become approximately `#606060` and `#636363`. Use them for separate labeled items on the neutral surface. For an amber indicator on a blue button, add a reliably contrasting separator or move the indicator outside the button. Give a warning a distinct shape or label.

### A starting palette, with roles

These are illustrative pairs calculated in sRGB. Ratios use the specified surface in each column unless the row names another background. They are not certified for any physical monitor.

| Role | Light appearance | Dark appearance |
|---|---|---|
| Main surface | `#F7F8FA` | `#161B24` |
| Reading text | `#182235` · 14.98:1 | `#F2F5FB` · 15.81:1 |
| Supporting text | `#506078` · 6.02:1 | `#AFBCD0` · 8.98:1 |
| Action blue | `#005CC8` · 5.87:1 | `#80B7FF` · 8.33:1 |
| Text on a solid blue action | `#FFFFFF` · 6.24:1 | `#161B24` · 8.33:1 |
| Amber for a labeled exception | `#905500` · 5.67:1 | `#FFBE66` · 10.53:1 |
| Raised surface | `#FFFFFF` · 1.06:1 | `#222B39` · 1.21:1 |

The raised fills are intentionally subtle. If the card must remain identifiable, add spacing, a header or a sufficiently strong boundary. Never make a required input or state identifiable only by that small fill change. A second example is `#FF8000`. White lettering on this orange yields just 2.52:1. Dark `#182235` lettering on exactly the same orange gives 6.32:1. **Preserve the desired accent by choosing its foreground deliberately.**

### How to decide what gets color

1. Sketch the information hierarchy in neutral tones. Keep body text clear, supporting labels legible and decorative structure quiet.
2. Give the frequent action one recognizable hue family. Reserve stronger or less frequent colors for changes that merit attention. Separate decoration, interaction and status in the palette so a brand update cannot silently recolor warnings.
3. Allocate area by visual importance. A broad tinted sidebar can dominate a small primary button. Reduce sidebar chroma first. Treat 60/30/10 as an optional sketching exercise. It supplies no guarantee of harmony, visibility or appropriate urgency.
4. Test each role against its real neighbors in normal, hover, pressed, selected, focused, disabled and error states. Keep a selection marker alongside a wash. Use an underline for a link or a check for a selected row. Check with color-vision simulations and with people. Grayscale is one useful diagnostic and misses some color confusions.
5. Tune light and dark modes independently. A darker action blue typically works on a bright surface, with a lighter blue on charcoal. In [a proofreading experiment](https://pubmed.ncbi.nlm.nih.gov/25135324/), dark text on light supported better performance under the tested conditions. User preference, ambient light and the reading task still matter. Support both modes.

### Contrast without making everything loud

Use [WCAG 2.2 text contrast](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html), [non-text contrast](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html) and [use of color](https://www.w3.org/WAI/WCAG22/Understanding/use-of-color.html) as engineering references for SDR interfaces. WCAG is a web standard. These checks alone cannot establish native app accessibility.

- Aim for at least **4.5:1** for ordinary text and **3:1** for qualifying large text, generally 18 pt regular or 14 pt bold and above. Supporting or placeholder text also needs to be readable. 4.49 does not pass 4.5.
- Aim for **3:1** for visual information necessary to identify active controls, states and meaningful graphics against their adjacent colors. Decorative dividers and every pair of neighboring surfaces do not all require this. Inactive controls are exempt from those WCAG minimums. Keep them understandable.
- For small, thin or important information, build in margin. I would aim around **7:1 or more** for sustained reading where practical and adjust type weight and size. This is a design target. The minimum is not a measure of comfort.
- Check the intended text color with its opacity against the resolved local background. Exclude glyph-edge antialiasing from the formal color check. Then inspect actual rendered stems, punctuation, icons and thin lines at normal scale. A mathematically sufficient thin line can still look weak.
- Make the surface hierarchy quiet through spacing, alignment, area, typography and restrained chroma. Reducing the contrast of necessary text is a poor way to obtain subtlety.

## 5. Opacity is both arithmetic and perception

Alpha controls a layer’s numerical contribution. The apparent transparency also depends on the lightness, contrast and structure of the background. In [controlled neutral-filter experiments](https://pubmed.ncbi.nlm.nih.gov/15086308/), the same simulated filter looked less transparent against lower-contrast or dimmer backgrounds. [Research on contour junctions](https://pubmed.ncbi.nlm.nih.gov/9404492/) helps explain why a background edge continuing across a sheet can make the sheet look transparent.

An opaque solid color and a translucent overlay can produce identical pixels on a flat background. Scroll a photograph under both and the difference becomes obvious. Decide whether seeing that photograph serves the task.

### The equations that matter

For an opaque background and normal source-over blending, in the renderer’s chosen working space,

```text
result = alpha × foreground + (1 − alpha) × background
change from background = alpha × (foreground − background)
```

A 20% blue overlay on blue can be invisible. A 20% blue overlay on yellow can change the color substantially. The tint has the same alpha. The channel differences and the eye’s response have changed.

- **Same tint, many coats.** Two 40% layers yield 64% effective opacity. Three yield 78.4%. For a stack of ordinary source-over layers, the original backdrop’s surviving fraction is the product of each layer’s (1 − alpha).
- **Different tints, order matters.** With a 40% top layer and 40% lower layer the weights are 40% top, 24% lower and 36% original background. Over `#F7F8FA`, blue `#005CC8` over orange `#FF8000` gives `#969DAA`. Reverse the order and the result is `#BFA38A`. Here blends use encoded sRGB with each layer rounded to 8-bit.
- **Group opacity differs from fill opacity.** Two overlapping opaque shapes faded together to 50% keep the overlap at 50% coverage. Fading each separately yields 75% in the overlap. Set a translucent panel fill separately so the text, icons and focus indicator stay crisp. [W3C compositing](https://www.w3.org/TR/compositing-1/) and [CSS group opacity](https://www.w3.org/TR/css-color-4/#transparency)
- **Filtering transparent edges.** Use premultiplied colors for filtering. A transparent red pixel should contribute zero red to its neighbor. For a linear-light implementation decode RGB, multiply by alpha, filter RGB and alpha together, and unpremultiply only if the next operation requires straight color. Alpha itself is linear. Avoid double multiplication and division by zero. [Filter Effects](https://www.w3.org/TR/filter-effects-1/) and [Direct2D alpha modes](https://learn.microsoft.com/en-us/windows/win32/direct2d/supported-pixel-formats-and-alpha-modes)

### Why “use 80% opacity” is incomplete

Half white over black produces about `#808080` if the encoded sRGB numbers are averaged. Averaging actual linear light and then encoding produces about `#BCBCBC`. Both can be intentional. A palette tested in one renderer can fail when carried unchanged into another.

I tested `#F2F5FB` text over a translucent `#161B24` panel. The panel sits on each of 4,913 backdrops, a 17 × 17 × 17 grid of encoded sRGB values including white and black. Each layer was rounded to 8-bit. The two 80% rows use exactly the same foreground, panel and numeric alpha.

| Panel and blending | Panel over white | Worst contrast with opaque text | Backgrounds below 4.5:1 | Below 4.5:1 with text also at 70% |
|---|---|---:|---:|---:|
| 80% panel, encoded sRGB | `#454950` | 8.28:1 | 0 | 0 |
| 80% panel, linear light | `#7D7E80` | 3.72:1 | 231 | 1,145 |
| 90% panel, linear light | `#5C5D60` | 6.03:1 | 0 | 0 |

The counts describe this grid. They cannot estimate how often real wallpapers cause a failure. In the last row the weakest 70% text reaches only **4.52:1**. That is a very small margin. In a second test with `#182235` text on an 80% `#F7F8FA` light panel, linear blending at 70% text opacity fell below 4.5:1 on **all 4,913** backgrounds. The opaque text cleared the target throughout.

**The practical lesson is to select a solid secondary text color first.** Lowering alpha couples text to every surface underneath it. If you need transparency, specify the permitted backdrop range, blend space, text color, minimum contrast and fallback together.

### A selection example

At 12% encoded-sRGB blue `#005CC8` over `#F7F8FA`, the selected row becomes `#D9E5F4`. The blue label has 4.89:1 contrast on that row, yet the row differs from its surroundings by just 1.20:1. Increasing the wash to 20% drops blue label contrast to 4.33:1. Keep the quieter wash and add a solid blue checkmark or leading bar. That solves identification without sacrificing the label.

## 6. Color, blur and moving backgrounds

Blur redistributes surrounding color. A normalized blur preserves a uniform white region, whatever the radius, away from boundaries. It can quiet small lettering yet leave a broad white sky just as bright. A red photograph behind translucent blue can push parts of the panel toward purple or gray. A simple screen-wide average misses the local patch behind a label.

**One controlled experiment.** I used alternating black and white stripes with equal area. All patterns have the same mean linear luminance. I applied a Gaussian blur of standard deviation 16 pixels, then a 60% `#161B24` tint in linear light and solid `#F2F5FB` text. The reported ratio uses the brightest resulting patch.

| Width of each stripe | Brightest backdrop luminance after blur, relative to white | Weakest text contrast |
|---|---:|---:|
| 2 px | 0.500 | 3.76:1 |
| 16 px | 0.505 | 3.73:1 |
| 64 px | 0.954 | 2.20:1 |
| 256 px | 1.000 | 2.10:1 |

Even the fully smoothed case missed 4.5:1. A stronger blur can suppress distracting detail. **A backing color controls the brightness range.** The background’s pattern also changes perceived color even after the numeric contrast test passes.

### A practical layer order

1. Capture the intended backdrop once, with enough padding for the blur kernel. Keep foreground content out of this capture.
2. Blur for the detail level you want to remove. Specify the actual kernel or standard deviation. Different tools give “radius” different meanings. Check outside edges for halos and seams.
3. If the backdrop competes with controls, reduce its chroma moderately. Check skin tones, green foliage, blue skies and red artwork. A completely gray plate may lose the connection to the content.
4. Add a neutral or gently colored tint. Bound the brightest patch behind light text, or the darkest patch behind dark text. A local scrim or solid strip under a title can preserve more of the photograph than darkening the whole panel.
5. Add any border, highlight and shadow for separation. Keep bright reflections and noise away from small text. Use the shadow as a depth cue, with an independent readable foreground.
6. Draw content at full intended strength. Use separate colors for primary and secondary text. Composite the next floating control against the resolved panel. Avoid repeatedly blurring the same scene and unintentionally compounding tint.
7. Test during scroll, animation, focus and wallpaper changes. If the backing adapts, stabilize the response to prevent flicker. Keep a safe backing during transitions. Offer an opaque alternative for reduced transparency and a stronger option for increased contrast.

### Calculate the necessary backing for a bounded case

For ordinary sRGB contrast calculations, decode the final foreground and background to linear RGB. Relative luminance Y is 0.2126 R + 0.7152 G + 0.0722 B. Contrast is (higher Y + 0.05) / (lower Y + 0.05). These normalized values are not nits. [WCAG contrast definition](https://www.w3.org/TR/WCAG22/#dfn-contrast-ratio)

For opaque light text, a uniform dark tint, ordinary source-over in **linear light**, and a known maximum backdrop luminance, the minimum tint opacity can be derived directly.

```text
brightest allowed panel = (Ytext + 0.05) / target − 0.05
minimum alpha = (Ybackdrop_max − brightest allowed panel) / (Ybackdrop_max − Ytint)
```

This assumes the tint is darker than the worst backdrop. If the backdrop is already safe, no tint is required for contrast. If the opaque tint fails, change the foreground or tint. For `#F2F5FB` text and `#161B24` tint over white, 4.5:1 requires approximately 84.55% tint before rounding and 7:1 requires about 92.26%. These values apply only to this combination. Leave margin.

For opaque dark text, the darkest acceptable panel is target × (Ytext + 0.05) − 0.05. Use the darkest backdrop and a lighter tint. For display-encoded blending, translucent text, colored filters, gradients, HDR tone mapping or other blend modes, evaluate the actual pipeline. Test every critical label’s local background, including the changing content underneath it.

## 7. What to borrow from working products

| Source | Documented approach | Transferable lesson |
|---|---|---|
| [Apple design guidance](https://developer.apple.com/design/human-interface-guidelines/materials) and [Liquid Glass presentation](https://developer.apple.com/videos/play/wwdc2025/219/) | Glass responds to its size and content behind it. Scroll edges help separate moving content from controls. | Treat navigation as a distinct layer. Use an opaque or sufficiently backed reading area when content must stay stable. |
| [Windows Acrylic](https://learn.microsoft.com/en-us/windows/apps/develop/ui/in-app-acrylic) | Tint, background contribution and a fallback color are independently controllable. | Provide a designed solid fallback. A transparent surface needs a policy for what comes through. |
| [Android Material color](https://developer.android.com/design/ui/mobile/guides/styles/color) | Primary, secondary, tertiary and neutral families have tonal variants and paired foregrounds. | Specify both the surface and what can be drawn on it. Give the same role different tones in light and dark modes. |
| [Atlassian color system](https://atlassian.design/foundations/color/) and [accents](https://atlassian.design/foundations/color/accents/) | Distinguishes decorative accents, meaningful roles, transparent neutrals and different element types. | Author a color for a purpose such as selected background or warning icon. Avoid relying on a single brand swatch for every purpose. |
| [US Web Design System](https://designsystem.digital.gov/design-tokens/color/overview/) | Grades are constrained to luminance ranges so designers can predict usable pairs. | Define and test allowed foreground/background pairs. Its grade differences only work with a scale constructed to those bounds. |
| [Xbox accessibility guidance and Minecraft examples](https://learn.microsoft.com/en-us/gaming/accessibility/xbox-accessibility-guidelines/102) | Adjustable chat backing, outlines and solid text backgrounds help a HUD survive scene changes. | Protect the label locally. Give the user control over backing strength, especially for subtitles and overlays. |
| [The Last of Us Part II accessibility options](https://www.playstation.com/en-us/games/the-last-of-us-part-ii/accessibility/) | A high-contrast display mode makes important elements easier to separate from the scene. | An alternate presentation can reduce background competition when recognition is central to the task. |

## 8. A release check for mixed-quality screens

Start with the BenQ in daily use. Repeat on the Mac in the controlled and ordinary modes above. Use the same task for each check.

| Test | Pass condition | First change to try |
|---|---|---|
| Dim room, dark theme, normal brightness | Text, selection and focus survive near-black surfaces. No need to lean forward. | Lift the affected tones or add a clear indicator. |
| Daylight and reflected glare | Supporting text and inactive-window context remain understandable. | Increase local contrast or stroke weight and reduce reflections. |
| Pale theme, fine edges | Inputs remain identifiable if a subtle border vanishes. | Strengthen the required boundary. Keep decorative rules quiet. |
| Colorful image, saturated gradient, full white and full black | Text, icons and status remain clear over all backgrounds. | Strengthen backing under the affected controls. |
| Scroll and animation | No momentary disappearance or rapid polarity switching. | Stabilize the base layer throughout the transition. |
| Reduced saturation, color-vision simulations and grayscale | A person can still tell selected, warning, error and success apart. | Add a label, icon, shape or spatial cue. |
| Real task with both screens | The same thing attracts attention first. The person can read, act and notice failure without hunting. | If all accents compete, quiet the surrounding colors before boosting the focal one. |

Ask two questions separately. “What did you notice first?” tests hierarchy. “Which version would you want to use for an hour?” tests preference. Add a task such as finding the selected file or reading a subtitle during motion to check performance. A pleasant palette and a readable interface should both survive the comparison.

## Appendix · Reproducing the numerical checks

The script uses Python 3 and NumPy. It models SDR sRGB and normal source-over with an opaque final backdrop. The color grid has 17 evenly spaced encoded samples per channel. The simulated panel and final text are rounded to 8-bit at each stage. Stripe tests use a repeating 1,024-pixel signal with a normalized Gaussian truncated at four standard deviations. This is a mathematical test, without a monitor profile, real gamma measurements, font rasterization or human participants.

```python
import numpy as np

weights = np.array([0.2126, 0.7152, 0.0722])

def rgb(code):
    return np.array(list(bytes.fromhex(code))) / 255

def decode(x):
    return np.where(x <= 0.04045, x / 12.92, ((x + 0.055) / 1.055) ** 2.4)

def encode(x):
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * x ** (1 / 2.4) - 0.055)

def rounded(x):
    return np.floor(np.clip(x, 0, 1) * 255 + 0.5) / 255

def over(fg, bg, alpha, linear):
    if linear:
        return rounded(encode(alpha * decode(fg) + (1 - alpha) * decode(bg)))
    return rounded(alpha * fg + (1 - alpha) * bg)

def contrast(fg, bg):
    a, b = decode(fg) @ weights, decode(bg) @ weights
    return (np.maximum(a, b) + 0.05) / (np.minimum(a, b) + 0.05)

samples = np.linspace(0, 1, 17)
grid = np.array(np.meshgrid(samples, samples, samples)).reshape(3, -1).T
for ink, fill in [('F2F5FB', '161B24'), ('182235', 'F7F8FA')]:
    for alpha, linear in [(0.8, False), (0.8, True), (0.9, True)]:
        panel = over(rgb(fill), grid, alpha, linear)
        opaque = contrast(rgb(ink), panel)
        dimmed = contrast(over(rgb(ink), panel, 0.7, linear), panel)
        print(fill, alpha, linear, round(opaque.min(), 3),
              (opaque < 4.5).sum(), (dimmed < 4.5).sum())

sigma = 16
pad = 4 * sigma
kernel = np.exp(-0.5 * (np.arange(-pad, pad + 1) / sigma) ** 2)
kernel /= kernel.sum()
for width in [2, 16, 64, 256]:
    stripes = (np.arange(1024) // width) % 2
    blurred = np.convolve(np.pad(stripes, pad, mode='wrap'), kernel, mode='valid')
    panel = rounded(encode(0.4 * blurred[:, None] + 0.6 * decode(rgb('161B24'))))
    print(width, round(blurred.max(), 4), round(contrast(rgb('F2F5FB'), panel).min(), 3))
```
