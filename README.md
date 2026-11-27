# fcp-direct-mcp

MCP (Model Context Protocol) server untuk mengontrol **Final Cut Pro** (`com.apple.FinalCutApp`) di macOS **secara langsung (live)** — **tanpa export/import XML**, **tanpa menggandakan aplikasi**, dan **tanpa memodifikasi/inject file aplikasi Final Cut Pro**.

Dengan server ini, AI assistant (seperti Antigravity, Claude Desktop, Cursor, dll.) dapat membaca kondisi timeline/UI Final Cut Pro dan melakukan editing langsung pada timeline yang sedang terbuka.

---

## Arsitektur

- **`swift/FCPBridge.swift` → `bin/fcp-bridge`**: Binary Swift native yang menggunakan:
  - `NSWorkspace` & `NSRunningApplication` (menargetkan `com.apple.FinalCutApp` asli)
  - macOS Accessibility API (`AXUIElement`) untuk membaca UI, menu bar, timecode, kontrol Inspector, dan menekan/mengubah nilai kontrol langsung
  - `CGEvent` untuk navigasi playhead, shortcut edit, dan aksi mouse presisi
  - `screencapture` untuk memotret jendela Final Cut Pro secara visual
- **`server.py`**: FastMCP server Python yang membungkus `bin/fcp-bridge` dan `osascript` (JXA ke `ProEditor.sdef` resmi milik Final Cut Pro) menjadi **16 MCP tools**.

---

## Persyaratan

- **macOS** dengan **Final Cut Pro** terinstal (`com.apple.FinalCutApp`)
- **Python 3.10+**
- **Xcode Command Line Tools** (`swiftc`, hanya jika ingin meng-compile ulang `bin/fcp-bridge`)

---

## Instalasi & Setup

1. **Clone repository ini:**
   ```bash
   git clone https://github.com/arproductionaudio-web/fcp-direct-mcp.git
   cd fcp-direct-mcp
   ```

2. **Buat virtual environment & install dependensi:**
   ```bash
   python3 -m venv .venv
   source .venv/bin/activate
   pip install -r requirements.txt
   ```

3. **(Opsional) Compile ulang binary Swift:**
   Binary `bin/fcp-bridge` sudah tersedia. Jika Anda mengedit `swift/FCPBridge.swift` atau ingin build ulang untuk arsitektur Mac Anda:
   ```bash
   swiftc -O -framework Cocoa -framework ApplicationServices -framework CoreGraphics \
     swift/FCPBridge.swift -o bin/fcp-bridge
   ```

4. **Aktifkan Izin macOS:**
   - **Accessibility**: `System Settings > Privacy & Security > Accessibility` — aktifkan untuk Terminal / IDE / aplikasi MCP client Anda (wajib untuk `AXUIElement` & `CGEvent`).
   - **Automation**: Izinkan kontrol ke `Final Cut Pro` saat popup macOS muncul pertama kali (untuk membaca library/project via `ProEditor.sdef`).
   - **Screen Recording** *(opsional, hanya untuk `fcp_capture_window`)*: agar screenshot jendela FCP menyertakan konten window.

---

## Konfigurasi MCP Client

Tambahkan konfigurasi berikut ke file MCP config client Anda (misalnya `mcp_config.json` atau `claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "fcp-direct": {
      "command": "/PATH/KE/fcp-direct-mcp/.venv/bin/python",
      "args": ["/PATH/KE/fcp-direct-mcp/server.py"]
    }
  }
}
```

> Ganti `/PATH/KE/fcp-direct-mcp` dengan path folder hasil clone di komputer Anda.

---

## Daftar MCP Tools (16 Tools)

### 1. Status & Informasi Project
| Tool | Fungsi |
| --- | --- |
| `fcp_status` | Cek apakah Final Cut Pro sedang berjalan, status izin Accessibility, dan daftar window FCP. |
| `fcp_launch` | Membuka aplikasi Final Cut Pro asli tanpa memodifikasi atau menggandakan aplikasi. |
| `fcp_get_library_info` | Membaca Library, Event, Project, Sequence, FPS, durasi, dan format timecode via `ProEditor.sdef`. |

### 2. Inspeksi UI & Verifikasi Visual
| Tool | Fungsi |
| --- | --- |
| `fcp_read_ui_state` | Membaca judul window aktif, timecode viewer, elemen fokus, dan kontrol Inspector yang terlihat. |
| `fcp_inspect_ui` | Menelusuri pohon Accessibility UI FCP untuk mencari `ax_path` dan koordinat layar kontrol. |
| `fcp_capture_window` | Mengambil screenshot jendela Final Cut Pro sebagai file PNG untuk verifikasi visual. |

### 3. Navigasi & Playback
| Tool | Fungsi |
| --- | --- |
| `fcp_playback` | Kontrol playback & navigasi playhead (`toggle`, `play_pause`, `play_forward`, `play_reverse`, `stop`, `go_to_start`, `go_to_end`, `next_frame`, `prev_frame`, `next_10_frames`, `prev_10_frames`, `next_edit`, `prev_edit`, `next_marker`, `prev_marker`). |
| `fcp_goto_timecode` | Memindahkan playhead ke timecode tertentu (contoh: `00:01:23:12`, `12312`, `+30`, `-15`). |

### 4. Editing Langsung di Timeline
| Tool | Fungsi |
| --- | --- |
| `fcp_timeline_edit` | Melakukan aksi edit langsung di timeline tanpa XML (lihat daftar aksi di bawah). |
| `fcp_batch_edit` | Menjalankan beberapa langkah edit berurutan (`goto_timecode`, `playback`, `edit`, `menu`, `shortcut`, `wait`). |

**Aksi yang didukung `fcp_timeline_edit`:**
- **Cuts & Trims**: `blade`, `blade_all`, `trim_start`, `trim_end`, `trim_to_playhead`, `extend_edit`, `delete`, `ripple_delete`
- **Arrange / Insert**: `connect`, `insert`, `append`, `overwrite`, `insert_gap`, `compound_clip`, `create_storyline`, `lift_from_storyline`, `overwrite_to_primary`
- **Selection & Range**: `select_clip_at_playhead`, `select_all`, `deselect_all`, `set_range_start`, `set_range_end`, `clear_range`
- **Audio & Video**: `detach_audio`, `expand_audio`, `enable_disable`, `solo`, `volume_up`, `volume_down`
- **Titles, Transitions & Markers**: `add_transition`, `add_basic_title`, `add_lower_third`, `add_marker`, `add_todo_marker`, `add_chapter_marker`, `delete_marker`
- **Color, Retime & Panels**: `auto_enhance`, `retime_editor`, `freeze_frame`, `hold_frame`, `color_board`, `toggle_inspector`
- **History & Tools**: `undo`, `redo`, `tool_select`, `tool_trim`, `tool_position`, `tool_range`, `tool_blade`, `tool_zoom`, `toggle_snapping`, `toggle_skimming`

### 5. Menu, Inspector & Input Langsung
| Tool | Fungsi |
| --- | --- |
| `fcp_list_menus` | Menampilkan daftar item menu bar FCP beserta shortcut-nya (bisa difilter per menu utama). |
| `fcp_click_menu` | Mengklik item menu bar FCP menggunakan pemisah `>` (contoh: `Edit>Blade All`, `Modify>Retime>Slow (50%)`). |
| `fcp_set_inspector_value` | Mengubah nilai (`AXValue`) slider, text field, atau checkbox di Inspector berdasarkan `ax_path`. |
| `fcp_press_ui_element` | Menekan tombol, checkbox, tab, atau popup menu UI berdasarkan `ax_path`. |
| `fcp_send_shortcut` | Mengirim shortcut keyboard langsung ke FCP (contoh: `cmd+b`, `opt+[`, `cmd+shift+z`). |
| `fcp_mouse_action` | Mengirim aksi mouse (`click`, `double_click`, `right_click`, `drag`) pada koordinat layar tertentu. |
