# Icons in the drawn diagrams, and the site's fonts

The diagrams of the guide use icons of other projects, and the site uses two
fonts of other projects. The site serves this file at
`assets/diagrams/NOTICE.txt`.

| What | From | Licence |
|---|---|---|
| Kubernetes icons, `icons/kubernetes/*.svg` | [kubernetes/community](https://github.com/kubernetes/community/tree/a620d469b204a55912856084eae1f92a299b4852/icons), folder `icons/svg`, commit `a620d469b204a55912856084eae1f92a299b4852`, unchanged | Apache-2.0 or CC-BY-4.0, at the user's choice; used here under Apache-2.0 (`icons/kubernetes/LICENSE`) |
| Product logos | [SVG Logos](https://github.com/gilbarbara/logos) by Gil Barbara, npm package `@iconify-json/logos` | CC0-1.0 |
| Product logos | [Devicon](https://github.com/devicons/devicon) by konpa, npm package `@iconify-json/devicon` | MIT |
| Plain glyphs, drawn into the diagrams | [Lucide](https://github.com/lucide-icons/lucide), npm package `@iconify-json/lucide` | ISC; the glyphs that come from Feather: MIT |

The versions of the npm packages are in `package-lock.json`. `lib/icons.mjs`
says which package each icon comes from.

## Fonts

| What | From | Licence |
|---|---|---|
| Roboto, the text of the site and of the diagrams. Copyright 2011 The Roboto Project Authors | [googlefonts/roboto-classic](https://github.com/googlefonts/roboto-classic), npm package `@fontsource/roboto` | SIL Open Font License 1.1 |
| Roboto Mono, the code of the site. Copyright 2015 The Roboto Mono Project Authors | [googlefonts/robotomono](https://github.com/googlefonts/robotomono), npm package `@fontsource/roboto-mono` | SIL Open Font License 1.1 |

The site serves the woff2 files of these packages unchanged, from
`assets/fonts/`, and text is measured with the same Roboto while drawing. The
licence asks that its text and the copyright line go wherever the font files
go, and that the fonts are not sold by themselves. Each package's licence file
holds both and is served next to the fonts, as
`assets/fonts/LICENSE-roboto.txt` and `assets/fonts/LICENSE-roboto-mono.txt`.
Neither font declares a Reserved Font Name.

## Trademarks

The logos are trademarks of their owners, and the Kubernetes logo is a
registered trademark of The Linux Foundation. They are used only to name the
product that a box stands for. Their use does not mean that an owner endorses
this guide or is connected with it. A licence for a drawing of a logo gives no
right to the trademark.

## Licence texts

### Devicon (MIT)

Copyright (c) 2015 konpa

### Glyphs of Lucide that come from Feather (MIT)

Copyright (c) 2013-present Cole Bemis

### Text of the MIT licence, for both

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

### Lucide (ISC)

Copyright (c) 2026 Lucide Icons and Contributors

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
