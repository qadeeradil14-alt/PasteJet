# PasteJet

**100% local macOS trackpad utility for back-to-back FIFO screenshot snapping, on-device Apple Vision OCR, Liquid Glass floating pins, and a 5-item Clipboard Strip.**

Works natively on both **Magic Trackpad** (Bluetooth) and **MacBook built-in trackpads** at 120Hz with zero cloud APIs.

## Gestures
- **3-Finger Double-Tap:** Snap a screen region into a back-to-back FIFO queue (`#1 → #2 → #3…`, up to 12 items).
- **1 Three-Finger Tap:** Paste the next queued capture in exact capture order (`⌘V`).
- **Hold `⌥` (Option) while dragging:** On-device Apple Vision OCR (`VNRecognizeTextRequest`) — grabs editable text directly into your queue & clipboard.
- **Hold `⇧` (Shift) while dragging:** Quick-Pin — pins the capture as a draggable, scroll-to-zoom, always-on-top Liquid Glass card with hover buttons for Copy Image, Grab Text (OCR), and Close.
- **2-Finger Upper-Trackpad Double-Tap:** Opens the 5-item Liquid Glass Clipboard Strip (automatically skips password-manager `ConcealedType` items).

## Build & Package (macOS 14+, Swift 6)
```bash
bash scripts/package.sh
cp -R dist/PasteJet.app /Applications/PasteJet.app
open /Applications/PasteJet.app
```
