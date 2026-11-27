#!/usr/bin/env python3
"""Direct Final Cut Pro MCP Server (zero XML, zero app duplication, zero binary modification)."""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any

from mcp.server.fastmcp import FastMCP

BASE_DIR = Path(__file__).resolve().parent
BRIDGE_BIN = BASE_DIR / "bin" / "fcp-bridge"
FCP_BUNDLE_ID = "com.apple.FinalCutApp"

mcp = FastMCP(
    name="fcp-direct",
    instructions=(
        "Direct live control of Final Cut Pro via macOS Accessibility (AXUIElement), "
        "CGEvent input, official ProEditor.sdef Apple Events, and live window capture. "
        "Does not duplicate or modify Final Cut Pro.app and does not require XML export/import. "
        "Recommended flow: fcp_status -> fcp_get_library_info / fcp_read_ui_state -> "
        "edit via fcp_goto_timecode / fcp_timeline_edit / fcp_click_menu / fcp_set_inspector_value -> "
        "verify with fcp_read_ui_state or fcp_capture_window."
    ),
)

_MODIFIER_ALIASES = {
    "cmd": "cmd",
    "command": "cmd",
    "shift": "shift",
    "opt": "opt",
    "option": "opt",
    "alt": "opt",
    "ctrl": "ctrl",
    "control": "ctrl",
}

_PLAYBACK_ACTIONS: dict[str, tuple[str, str]] = {
    "toggle": ("space", ""),
    "play_pause": ("space", ""),
    "play_forward": ("l", ""),
    "play_reverse": ("j", ""),
    "stop": ("k", ""),
    "go_to_start": ("home", ""),
    "go_to_end": ("end", ""),
    "next_frame": ("right", ""),
    "prev_frame": ("left", ""),
    "next_10_frames": ("right", "shift"),
    "prev_10_frames": ("left", "shift"),
    "next_edit": ("down", ""),
    "prev_edit": ("up", ""),
    "next_marker": ("'", "ctrl"),
    "prev_marker": (";", "ctrl"),
}

# Maps semantic timeline actions to either ("key", key, modifiers) or ("menu", "Menu>Item")
_TIMELINE_ACTIONS: dict[str, tuple[str, ...]] = {
    # Cuts & Trims
    "blade": ("key", "b", "cmd"),
    "blade_all": ("key", "b", "cmd,shift"),
    "trim_start": ("key", "[", "opt"),
    "trim_end": ("key", "]", "opt"),
    "trim_to_playhead": ("key", "\\", "opt"),
    "extend_edit": ("key", "x", "shift"),
    "delete": ("key", "delete", ""),
    "ripple_delete": ("key", "delete", "shift"),
    # Arrange / Insert
    "connect": ("key", "q", ""),
    "insert": ("key", "w", ""),
    "append": ("key", "e", ""),
    "overwrite": ("key", "d", ""),
    "insert_gap": ("key", "w", "opt"),
    "compound_clip": ("key", "g", "opt"),
    "create_storyline": ("key", "g", "cmd"),
    "lift_from_storyline": ("key", "up", "opt,cmd"),
    "overwrite_to_primary": ("key", "down", "opt,cmd"),
    # Selection & Range
    "select_clip_at_playhead": ("key", "c", ""),
    "select_all": ("key", "a", "cmd"),
    "deselect_all": ("key", "a", "cmd,shift"),
    "set_range_start": ("key", "i", ""),
    "set_range_end": ("key", "o", ""),
    "clear_range": ("key", "x", "opt"),
    # Audio & Video
    "detach_audio": ("key", "s", "ctrl,opt"),
    "expand_audio": ("key", "s", "ctrl"),
    "enable_disable": ("key", "v", ""),
    "solo": ("key", "s", "opt"),
    "volume_up": ("key", "=", "ctrl"),
    "volume_down": ("key", "-", "ctrl"),
    # Titles, Transitions, Markers
    "add_transition": ("key", "t", "cmd"),
    "add_basic_title": ("key", "t", "ctrl"),
    "add_lower_third": ("key", "t", "ctrl,shift"),
    "add_marker": ("key", "m", ""),
    "add_todo_marker": ("menu", "Mark>Markers>Add To-Do Marker"),
    "add_chapter_marker": ("menu", "Mark>Markers>Add Chapter Marker"),
    "delete_marker": ("key", "m", "ctrl"),
    # Color, Retime & Panels
    "auto_enhance": ("key", "b", "opt,cmd"),
    "retime_editor": ("key", "r", "cmd"),
    "freeze_frame": ("key", "f", "opt"),
    "hold_frame": ("key", "h", "shift"),
    "color_board": ("key", "6", "cmd"),
    "toggle_inspector": ("key", "4", "cmd"),
    # History & Tools
    "undo": ("key", "z", "cmd"),
    "redo": ("key", "z", "cmd,shift"),
    "tool_select": ("key", "a", ""),
    "tool_trim": ("key", "t", ""),
    "tool_position": ("key", "p", ""),
    "tool_range": ("key", "r", ""),
    "tool_blade": ("key", "b", ""),
    "tool_zoom": ("key", "z", ""),
    "toggle_snapping": ("key", "n", ""),
    "toggle_skimming": ("key", "s", ""),
}


def _run_bridge(*args: str, timeout: float = 20.0) -> dict[str, Any] | list[Any]:
    if not BRIDGE_BIN.exists():
        return {
            "ok": False,
            "error": f"Bridge binary not found at {BRIDGE_BIN}. Recompile swift/FCPBridge.swift.",
        }
    try:
        proc = subprocess.run(
            [str(BRIDGE_BIN), *args],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": f"fcp-bridge timed out after {timeout:g}s"}
    except OSError as exc:
        return {"ok": False, "error": f"Failed to run fcp-bridge: {exc}"}

    stdout = (proc.stdout or "").strip()
    stderr = (proc.stderr or "").strip()
    if stdout:
        try:
            return json.loads(stdout)
        except json.JSONDecodeError:
            pass
    return {
        "ok": False,
        "error": stderr or stdout or f"fcp-bridge exited with code {proc.returncode}",
    }


def _parse_shortcut(shortcut: str) -> tuple[str, str]:
    tokens = [t.strip().lower() for t in shortcut.split("+") if t.strip()]
    if not tokens:
        raise ValueError("Empty shortcut")
    mods: list[str] = []
    keys: list[str] = []
    for tok in tokens:
        mod = _MODIFIER_ALIASES.get(tok)
        if mod:
            if mod not in mods:
                mods.append(mod)
        else:
            keys.append(tok)
    if len(keys) != 1:
        raise ValueError(f"Shortcut must contain exactly one key, got: {shortcut!r}")
    return keys[0], ",".join(mods)


@mcp.tool()
def fcp_status() -> dict[str, Any]:
    """Check if Final Cut Pro is running, Accessibility permission is granted, and list FCP windows."""
    res = _run_bridge("status")
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_launch() -> dict[str, Any]:
    """Launch the original installed Final Cut Pro app without modifying or duplicating it."""
    res = _run_bridge("launch", timeout=25.0)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_get_library_info() -> dict[str, Any]:
    """Read open Libraries, Events, Projects, Sequences, FPS, Duration, and Timecode Format via ProEditor.sdef."""
    status = _run_bridge("status")
    if isinstance(status, dict) and not status.get("running"):
        return {"ok": False, "error": "Final Cut Pro is not running. Call fcp_launch() first."}

    jxa = f"""
function run() {{
    const fcp = Application("{FCP_BUNDLE_ID}");
    const libs = fcp.libraries();
    const out = [];
    for (let i = 0; i < libs.length; i++) {{
        const lib = libs[i];
        const eventsOut = [];
        const events = lib.events();
        for (let j = 0; j < events.length; j++) {{
            const ev = events[j];
            const projsOut = [];
            const projs = ev.projects();
            for (let k = 0; k < projs.length; k++) {{
                const p = projs[k];
                const seq = p.sequence();
                let dur = null;
                let fd = null;
                let fps = null;
                let tc = null;
                if (seq) {{
                    const d = seq.duration();
                    const f = seq.frameDuration();
                    dur = d ? (d.value / d.timescale) : null;
                    fd = f ? {{value: f.value, timescale: f.timescale}} : null;
                    fps = (f && f.value > 0) ? Math.round((f.timescale / f.value) * 1000) / 1000 : null;
                    tc = seq.timecodeFormat();
                }}
                projsOut.push({{
                    name: p.name(),
                    id: p.id(),
                    durationSeconds: dur,
                    fps: fps,
                    frameDuration: fd,
                    timecodeFormat: tc
                }});
            }}
            eventsOut.push({{
                name: ev.name(),
                id: ev.id(),
                projects: projsOut
            }});
        }}
        out.push({{
            name: lib.name(),
            id: lib.id(),
            file: lib.file() ? lib.file().toString() : null,
            events: eventsOut
        }});
    }}
    return JSON.stringify({{
        ok: true,
        appName: fcp.name(),
        version: fcp.version(),
        libraries: out
    }});
}}
""".strip()

    try:
        proc = subprocess.run(
            ["osascript", "-l", "JavaScript", "-e", jxa],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
    except OSError as exc:
        return {"ok": False, "error": f"osascript failed: {exc}"}

    if proc.returncode != 0:
        return {"ok": False, "error": (proc.stderr or proc.stdout or "osascript error").strip()}
    try:
        return json.loads(proc.stdout.strip())
    except json.JSONDecodeError:
        return {"ok": False, "error": f"Invalid JSON from osascript: {proc.stdout}"}


@mcp.tool()
def fcp_read_ui_state() -> dict[str, Any]:
    """Read active window title, viewer timecodes, focused element, and visible Inspector controls via Accessibility API."""
    res = _run_bridge("read-state", timeout=15.0)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_inspect_ui(
    max_depth: int = 4,
    role: str | None = None,
    filter_text: str | None = None,
) -> dict[str, Any]:
    """Inspect FCP's live Accessibility UI tree to find AX paths and screen coordinates for controls."""
    args = ["inspect-ui", "--depth", str(max(1, min(max_depth, 10)))]
    if role:
        args.extend(["--role", role])
    if filter_text:
        args.extend(["--filter", filter_text])
    res = _run_bridge(*args, timeout=20.0)
    return res if isinstance(res, dict) else {"ok": True, "tree": res}


@mcp.tool()
def fcp_list_menus(top_menu: str | None = None) -> dict[str, Any]:
    """List live FCP menu bar items and shortcuts. Optionally filter by top menu name (e.g., 'Edit', 'Modify', 'Mark')."""
    args = ["list-menus"]
    if top_menu:
        args.extend(["--top", top_menu])
    res = _run_bridge(*args, timeout=20.0)
    if isinstance(res, list):
        return {"ok": True, "menus": res}
    return res


@mcp.tool()
def fcp_click_menu(menu_path: str) -> dict[str, Any]:
    """Click any FCP menu item via Accessibility API using '>' separators (e.g., 'Edit>Blade All' or 'Modify>Retime>Slow (50%)')."""
    res = _run_bridge("click-menu", "--path", menu_path)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_playback(action: str, repeat: int = 1) -> dict[str, Any]:
    """Control FCP playback & playhead navigation.

    Supported actions: toggle, play_pause, play_forward, play_reverse, stop,
    go_to_start, go_to_end, next_frame, prev_frame, next_10_frames, prev_10_frames,
    next_edit, prev_edit, next_marker, prev_marker.
    """
    spec = _PLAYBACK_ACTIONS.get(action)
    if not spec:
        return {
            "ok": False,
            "error": f"Unsupported action '{action}'. Valid: {', '.join(sorted(_PLAYBACK_ACTIONS))}",
        }
    key_name, mods = spec
    args = ["key", "--key", key_name, "--repeat", str(max(1, repeat))]
    if mods:
        args.extend(["--modifiers", mods])
    res = _run_bridge(*args)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_goto_timecode(timecode: str) -> dict[str, Any]:
    """Move FCP playhead to a specific timecode (e.g. '00:01:23:12', '12312', '+30', '-15')."""
    cleaned = timecode.strip()
    if not re.fullmatch(r"[+-]?\d{1,8}|(\d{1,2}[:;]){1,3}\d{1,2}", cleaned):
        return {"ok": False, "error": f"Invalid timecode format: {timecode!r}"}
    r1 = _run_bridge("key", "--key", "p", "--modifiers", "ctrl")
    if isinstance(r1, dict) and not r1.get("ok"):
        return r1
    time.sleep(0.12)
    digits = cleaned.replace(":", "").replace(";", "")
    r2 = _run_bridge("text", "--value", digits)
    if isinstance(r2, dict) and not r2.get("ok"):
        return r2
    time.sleep(0.08)
    r3 = _run_bridge("key", "--key", "return")
    if isinstance(r3, dict) and not r3.get("ok"):
        return r3
    return {"ok": True, "message": f"Moved playhead to {timecode}", "inputSent": digits}


@mcp.tool()
def fcp_timeline_edit(action: str) -> dict[str, Any]:
    """Perform a direct timeline edit in Final Cut Pro without XML.

    Actions:
    - Cuts/Trims: blade, blade_all, trim_start, trim_end, trim_to_playhead, extend_edit, delete, ripple_delete
    - Arrange: connect, insert, append, overwrite, insert_gap, compound_clip, create_storyline, lift_from_storyline, overwrite_to_primary
    - Selection/Range: select_clip_at_playhead, select_all, deselect_all, set_range_start, set_range_end, clear_range
    - Audio/Video: detach_audio, expand_audio, enable_disable, solo, volume_up, volume_down
    - Titles/Transitions/Markers: add_transition, add_basic_title, add_lower_third, add_marker, add_todo_marker, add_chapter_marker, delete_marker
    - Color/Retime/Panels: auto_enhance, retime_editor, freeze_frame, hold_frame, color_board, toggle_inspector
    - History/Tools: undo, redo, tool_select, tool_trim, tool_position, tool_range, tool_blade, tool_zoom, toggle_snapping, toggle_skimming
    """
    spec = _TIMELINE_ACTIONS.get(action)
    if not spec:
        return {
            "ok": False,
            "error": f"Unsupported timeline action '{action}'. Valid: {', '.join(sorted(_TIMELINE_ACTIONS))}",
        }
    if spec[0] == "menu":
        res = _run_bridge("click-menu", "--path", spec[1])
        return res if isinstance(res, dict) else {"ok": True, "data": res}
    _, key_name, mods = spec
    args = ["key", "--key", key_name]
    if mods:
        args.extend(["--modifiers", mods])
    res = _run_bridge(*args)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_batch_edit(steps: list[dict[str, Any]]) -> dict[str, Any]:
    """Execute a multi-step sequence of direct FCP edits.

    Each step dict supports:
    - {"type": "goto_timecode", "timecode": "00:00:10:00"}
    - {"type": "playback", "action": "next_frame", "repeat": 12}
    - {"type": "edit", "action": "blade"}
    - {"type": "menu", "path": "Modify>Retime>Slow (50%)"}
    - {"type": "shortcut", "shortcut": "cmd+b", "repeat": 1}
    - {"type": "wait", "seconds": 0.25}
    """
    results: list[dict[str, Any]] = []
    for idx, step in enumerate(steps):
        kind = step.get("type")
        if kind == "goto_timecode":
            res = fcp_goto_timecode(str(step.get("timecode", "")))
        elif kind == "playback":
            res = fcp_playback(str(step.get("action", "")), int(step.get("repeat", 1)))
        elif kind == "edit":
            res = fcp_timeline_edit(str(step.get("action", "")))
        elif kind == "menu":
            res = fcp_click_menu(str(step.get("path", "")))
        elif kind == "shortcut":
            res = fcp_send_shortcut(str(step.get("shortcut", "")), int(step.get("repeat", 1)))
        elif kind == "wait":
            secs = max(0.0, min(float(step.get("seconds", 0.2)), 10.0))
            time.sleep(secs)
            res = {"ok": True, "message": f"Waited {secs}s"}
        else:
            res = {"ok": False, "error": f"Unknown step type at index {idx}: {kind!r}"}
        results.append({"step": idx, "type": kind, **res})
        if not res.get("ok"):
            return {"ok": False, "failedStep": idx, "results": results}
        time.sleep(0.06)
    return {"ok": True, "completedSteps": len(results), "results": results}


@mcp.tool()
def fcp_set_inspector_value(ax_path: str, value: str) -> dict[str, Any]:
    """Set the AXValue of a slider, text field, or checkbox found via fcp_read_ui_state or fcp_inspect_ui."""
    res = _run_bridge("set-ax-value", "--path", ax_path, "--value", str(value))
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_press_ui_element(ax_path: str) -> dict[str, Any]:
    """Press a UI button, checkbox, tab, or popup menu found via fcp_inspect_ui."""
    res = _run_bridge("press-ax", "--path", ax_path)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_send_shortcut(shortcut: str, repeat: int = 1) -> dict[str, Any]:
    """Send a keyboard shortcut directly to FCP (e.g., 'cmd+b', 'opt+[', 'cmd+shift+z')."""
    try:
        key_name, mods = _parse_shortcut(shortcut)
    except ValueError as exc:
        return {"ok": False, "error": str(exc)}
    args = ["key", "--key", key_name, "--repeat", str(max(1, repeat))]
    if mods:
        args.extend(["--modifiers", mods])
    res = _run_bridge(*args)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_mouse_action(
    action: str,
    x: float,
    y: float,
    to_x: float | None = None,
    to_y: float | None = None,
) -> dict[str, Any]:
    """Send a mouse click, double_click, right_click, or drag at screen coordinates from fcp_inspect_ui."""
    args = ["mouse", "--action", action, "--x", str(x), "--y", str(y)]
    if to_x is not None and to_y is not None:
        args.extend(["--to-x", str(to_x), "--to-y", str(to_y)])
    res = _run_bridge(*args)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


@mcp.tool()
def fcp_capture_window(output_path: str | None = None) -> dict[str, Any]:
    """Capture the live Final Cut Pro window as a PNG screenshot for visual verification."""
    if not output_path:
        fd, tmp = tempfile.mkstemp(prefix="fcp-capture-", suffix=".png")
        os.close(fd)
        output_path = tmp
    else:
        Path(output_path).parent.mkdir(parents=True, exist_ok=True)
    res = _run_bridge("capture", "--output", output_path)
    return res if isinstance(res, dict) else {"ok": True, "data": res}


if __name__ == "__main__":
    mcp.run()
