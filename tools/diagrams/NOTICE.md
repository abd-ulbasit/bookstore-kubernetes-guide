# Icons and fonts in the drawn diagrams

The diagrams of the guide use icons of other projects. The site serves this
file next to them, at `assets/diagrams/NOTICE.txt`.

| What | From | Licence |
|---|---|---|
| Kubernetes icons, `icons/kubernetes/*.svg` | [kubernetes/community](https://github.com/kubernetes/community/tree/a620d469b204a55912856084eae1f92a299b4852/icons), folder `icons/svg`, commit `a620d469b204a55912856084eae1f92a299b4852`, unchanged | Apache-2.0 or CC-BY-4.0, at the user's choice; used here under Apache-2.0 (`icons/kubernetes/LICENSE`) |
| Product logos | [SVG Logos](https://github.com/gilbarbara/logos) by Gil Barbara, npm package `@iconify-json/logos` | CC0-1.0 |
| Product logos | [Devicon](https://github.com/devicons/devicon) by konpa, npm package `@iconify-json/devicon` | MIT |
| Plain glyphs, drawn into the diagrams | [Lucide](https://github.com/lucide-icons/lucide), npm package `@iconify-json/lucide` | ISC; the glyphs that come from Feather: MIT |

The versions of the npm packages are in `package-lock.json`. `lib/icons.mjs`
says which package each icon comes from.

Text is measured with Roboto from the npm package `@fontsource/roboto`
(OFL-1.1). The font files are used while drawing and are not part of the site.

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
