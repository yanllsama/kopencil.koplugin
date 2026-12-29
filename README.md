<h1 align="left"><img src="assets/kopencil-logo.svg" width="38" height="38" align="absmiddle" alt="KOPencil Logo">&nbsp; KOPencil</h1>

<p>
  <a href="https://github.com/yanllsama/kopencil.koplugin/releases/latest">
    <img src="https://img.shields.io/github/v/release/yanllsama/kopencil.koplugin?style=for-the-badge&color=0EA5E9" alt="Latest Release">
  </a>
  <a href="https://github.com/yanllsama/kopencil.koplugin/releases">
    <img src="https://img.shields.io/github/downloads/yanllsama/kopencil.koplugin/total?style=for-the-badge&color=0F172A" alt="Total Downloads">
  </a>
  <a href="https://github.com/yanllsama/kopencil.koplugin/releases/latest">
    <img src="https://img.shields.io/github/release-date/yanllsama/kopencil.koplugin?style=for-the-badge&color=334155" alt="Release Date">
  </a>
</p>

<p align="center">
  <img src="assets/01_hero.png" width="100%" alt="KOPencil — Ink that follows your EPUB text">
</p>

> | Info | Value |
> | :--- | :--- |
> | **Current Version** | `v1.10` |
> | **Author** | [`yanllsama`](https://github.com/yanllsama) |
> | **Compatibility** | KOReader (`2026.07+` native stylus support · automatic runtime bridge on older versions) |
> | **Platforms** | Kobo · Kindle · Android (S-Pen / Stylus) |
> | **Languages** | 10 languages (`en`, `tr`, `de`, `fr`, `es`, `it`, `pt`, `ru`, `ar`, `ja`) |

**KOPencil** is a fast, minimal stylus annotation, drawing, and highlighting plugin for **KOReader**.

Its standout capability is **Smart EPUB Text Tracking**: change your font size, typeface, or line spacing at any time — your underlines, highlights, circles, and handwritten notes stay anchored to their words, moving and scaling proportionally right along with the text.

---

## Smart EPUB Reflow Tracking

<p align="center">
  <img src="assets/02_epub_tracking.png" width="100%" alt="Smart EPUB Reflow Tracking — Smaller vs Larger Font">
</p>

- **Underlines & highlights** split cleanly across wrapped lines with zero jagged steps.
- **Multi-word circles & boxes** automatically open into smooth capsules when a phrase wraps across lines.
- **Freehand notes** stay anchored to their chapter or word as text reflows, with fast blank-space protection so drawing at the end of a chapter never stalls.
- **PDF & fixed-layout books** stay pixel-locked across zoom, crop, continuous scroll, and screen rotation.

---

## Modern Workspace & Annotated Pages

<p align="center">
  <img src="assets/03_workspace.png" width="100%" alt="Modern Floating Toolbar & Annotated Pages Browser">
</p>

- **Single clean Modern Toolbar** with a compact top-right action strip: **Undo / Redo**, **One-Tap Hide/Show Drawings**, **Annotated Pages Browser (`≡`)**, **Settings**, and **Close**.
- **6 distinct pen engines** (Fineliner, Ballpoint, Fountain, Calligraphy, Graphite, Marker), **Straight-line mode**, custom **Pen Case**, and a full **Color Spectrum** picker.
- **Export Annotated Pages Only (PDF)** alongside Single Page, Page Range, and Whole Book PDF/PNG export.
- **Safe Delete Prompts:** Page clearing asks for Yes/No confirmation; clearing the whole book requires typing `DELETE` (localized in all 10 languages) to prevent accidental loss.

---

## True-Color Night Mode & Fast E-Ink Writing

<p align="center">
  <img src="assets/04_night_mode.png" width="100%" alt="True-Color Night Mode on Kobo Libra Colour">
</p>

- **True-hue Night Mode:** Preserves real ink hues in dark mode and prevents KOReader's own text highlights from inverting into neon colors.
- **Fast, zero-stutter e-ink writing:** 16ms live stroke response on color e-ink (Kaleido 3), snapping finished words cleanly to true RGB without mid-stroke color glitches.
- **Zero system file edits:** Installs cleanly inside `koreader/plugins/` without touching KOReader's core files.

---

## Install

> **[Download the latest release from GitHub Releases ›](https://github.com/yanllsama/kopencil.koplugin/releases/latest)**

1. Download **`kopencil.koplugin.zip`** for Kobo / Kindle (or **`kopencil-android.koplugin.zip`** for Android tablets with stylus).
2. Extract the `kopencil.koplugin` folder into your device's `koreader/plugins/` directory.
3. Restart KOReader and open **Top Menu → Tools (🔧) → KOPencil**.
4. Future updates can be installed directly from **KOPencil → Updates & About** without losing your notes or settings.
