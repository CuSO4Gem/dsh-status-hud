// Windows PowerShell 5.1 reads a .ps1 file without a byte-order mark as ANSI.
// The floating window script is UTF-8 with Chinese text, so a stripped BOM turns
// every string into mojibake and the script fails to parse — the window then
// exits immediately and the plugin looks broken. Keep the encoding correct no
// matter which editor or patch tool touched the file: this runs before `pack`.
import { readFileSync, writeFileSync } from 'node:fs'

const file = new URL('../lib/hud-window.ps1', import.meta.url)
const text = readFileSync(file, 'utf8')
if (text.startsWith('\uFEFF')) {
  console.log('ensure-bom: lib/hud-window.ps1 already has a BOM')
} else {
  writeFileSync(file, '\uFEFF' + text, 'utf8')
  console.log('ensure-bom: BOM restored on lib/hud-window.ps1')
}
