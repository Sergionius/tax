"""Mac presence sensor: system idle time and screen-lock state via CoreGraphics ctypes.

The sensor deliberately loads CoreGraphics/CoreFoundation lazily and wraps every call in
a broad exception handler: an unavailable signal must degrade to ``None``/``False``
("no data") instead of breaking callers such as the remote-host heartbeat.
"""

from __future__ import annotations

import ctypes
import ctypes.util
import threading
from typing import Any, Optional

# Key in the CGSession dictionary that reflects the screen lock state.
SCREEN_LOCKED_KEY = b"CGSSessionScreenIsLocked"

# kCFStringEncodingUTF8
_CF_ENCODING_UTF8 = 0x08000100
# kCGEventSourceStateHIDSystemState — combined HID system state (keyboard/mouse).
_EVENT_SOURCE_HID_SYSTEM_STATE = 1
# kCGAnyEventMask — every event type counts towards the idle timer.
_ANY_EVENT_MASK = 0xFFFFFFFF

_framework_lock = threading.Lock()
_core_graphics: Any = None
_core_foundation: Any = None
_locked_key_ref: Any = None


def _load_framework(name: str) -> Any:
    """Load a system framework by name (macOS); raises on non-mac platforms."""
    path = ctypes.util.find_library(name) or f"/System/Library/Frameworks/{name}.framework/{name}"
    return ctypes.CDLL(path)


def _configure_core_graphics(lib: Any) -> None:
    lib.CGEventSourceSecondsSinceLastEventType.argtypes = [ctypes.c_uint32, ctypes.c_uint64]
    lib.CGEventSourceSecondsSinceLastEventType.restype = ctypes.c_double
    lib.CGSessionCopyCurrentDictionary.argtypes = []
    lib.CGSessionCopyCurrentDictionary.restype = ctypes.c_void_p


def _configure_core_foundation(lib: Any) -> None:
    lib.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    lib.CFStringCreateWithCString.restype = ctypes.c_void_p
    lib.CFDictionaryGetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    lib.CFDictionaryGetValue.restype = ctypes.c_void_p
    lib.CFBooleanGetValue.argtypes = [ctypes.c_void_p]
    lib.CFBooleanGetValue.restype = ctypes.c_bool
    lib.CFRelease.argtypes = [ctypes.c_void_p]
    lib.CFRelease.restype = None


def core_graphics_library() -> Any:
    """Lazily loaded CoreGraphics handle (tests monkeypatch this to avoid real calls)."""
    global _core_graphics
    if _core_graphics is None:
        with _framework_lock:
            if _core_graphics is None:
                lib = _load_framework("CoreGraphics")
                _configure_core_graphics(lib)
                _core_graphics = lib
    return _core_graphics


def core_foundation_library() -> Any:
    """Lazily loaded CoreFoundation handle (tests monkeypatch this to avoid real calls)."""
    global _core_foundation
    if _core_foundation is None:
        with _framework_lock:
            if _core_foundation is None:
                lib = _load_framework("CoreFoundation")
                _configure_core_foundation(lib)
                _core_foundation = lib
    return _core_foundation


def _screen_locked_key_ref(cf: Any) -> Any:
    """Immutable CFString key for ``CGSSessionScreenIsLocked``, created once and cached."""
    global _locked_key_ref
    if _locked_key_ref is None:
        with _framework_lock:
            if _locked_key_ref is None:
                _locked_key_ref = cf.CFStringCreateWithCString(None, SCREEN_LOCKED_KEY, _CF_ENCODING_UTF8)
    return _locked_key_ref


def system_idle_seconds() -> Optional[float]:
    """Seconds since the last user input event system-wide, or ``None`` when unavailable."""
    try:
        lib = core_graphics_library()
        seconds = lib.CGEventSourceSecondsSinceLastEventType(_EVENT_SOURCE_HID_SYSTEM_STATE, _ANY_EVENT_MASK)
        return float(seconds)
    except Exception:
        return None


def screen_is_locked() -> bool:
    """Whether the current GUI session reports a locked screen; ``False`` when unknown."""
    try:
        cg = core_graphics_library()
        cf = core_foundation_library()
        dictionary = cg.CGSessionCopyCurrentDictionary()
        if not dictionary:
            return False
        try:
            value = cf.CFDictionaryGetValue(dictionary, _screen_locked_key_ref(cf))
            if not value:
                return False
            return bool(cf.CFBooleanGetValue(value))
        finally:
            cf.CFRelease(dictionary)
    except Exception:
        return False


def user_is_active(idle_seconds: Optional[float], screen_locked: bool, threshold_seconds: float) -> bool:
    """A user is active when idle time is below the threshold and the screen is unlocked.

    A missing idle signal (``None``) never counts as activity: without fresh data the
    caller must assume the user may be away and deliver pushes immediately.
    """
    return idle_seconds is not None and idle_seconds < threshold_seconds and not screen_locked
