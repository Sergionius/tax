"""Unit tests for the Mac presence sensor (no real CoreGraphics calls in assertions)."""

import pytest

from tax import presence


class FakeCoreGraphics:
    """Stands in for the CoreGraphics handle; records calls instead of hitting macOS."""

    def __init__(self, idle_seconds=12.5, dictionary=None, idle_error=None, session_error=None):
        self.idle_seconds = idle_seconds
        self.dictionary = dictionary
        self.idle_error = idle_error
        self.session_error = session_error
        self.idle_calls = []
        self.session_calls = 0

    def CGEventSourceSecondsSinceLastEventType(self, state, event_mask):
        self.idle_calls.append((state, event_mask))
        if self.idle_error is not None:
            raise self.idle_error
        return self.idle_seconds

    def CGSessionCopyCurrentDictionary(self):
        self.session_calls += 1
        if self.session_error is not None:
            raise self.session_error
        return self.dictionary


class FakeCoreFoundation:
    """Stands in for the CoreFoundation handle; records calls and releases."""

    def __init__(self, value=1, boolean_value=True):
        self.value = value
        self.boolean_value = boolean_value
        self.created_strings = []
        self.lookup_keys = []
        self.boolean_calls = 0
        self.released = []

    def CFStringCreateWithCString(self, allocator, c_string, encoding):
        self.created_strings.append((allocator, c_string, encoding))
        return f"key-ref-{len(self.created_strings)}"

    def CFDictionaryGetValue(self, dictionary, key):
        self.lookup_keys.append(key)
        return self.value

    def CFBooleanGetValue(self, boolean_ref):
        self.boolean_calls += 1
        return self.boolean_value

    def CFRelease(self, ref):
        self.released.append(ref)


@pytest.fixture(autouse=True)
def fake_frameworks(monkeypatch):
    """Route every sensor call through fakes so tests never touch real frameworks."""
    graphics = FakeCoreGraphics()
    foundation = FakeCoreFoundation()
    monkeypatch.setattr(presence, "_core_graphics", graphics)
    monkeypatch.setattr(presence, "_core_foundation", foundation)
    monkeypatch.setattr(presence, "_locked_key_ref", None)
    return graphics, foundation


class TestUserIsActive:
    def test_idle_below_threshold_is_active(self):
        assert presence.user_is_active(10.0, False, 90.0) is True

    def test_idle_at_threshold_is_not_active(self):
        assert presence.user_is_active(90.0, False, 90.0) is False

    def test_idle_above_threshold_is_not_active(self):
        assert presence.user_is_active(300.0, False, 90.0) is False

    def test_locked_screen_overrides_small_idle(self):
        assert presence.user_is_active(1.0, True, 90.0) is False

    def test_missing_idle_signal_is_never_active(self):
        assert presence.user_is_active(None, False, 90.0) is False
        assert presence.user_is_active(None, True, 90.0) is False

    def test_zero_idle_is_active(self):
        assert presence.user_is_active(0.0, False, 90.0) is True


class TestSystemIdleSeconds:
    def test_returns_idle_seconds_from_core_graphics(self, fake_frameworks):
        graphics, _ = fake_frameworks
        graphics.idle_seconds = 42.5
        assert presence.system_idle_seconds() == 42.5

    def test_queries_hid_system_state_with_any_event_mask(self, fake_frameworks):
        graphics, _ = fake_frameworks
        presence.system_idle_seconds()
        assert graphics.idle_calls == [(1, 0xFFFFFFFF)]

    def test_returns_none_when_core_graphics_call_fails(self, fake_frameworks):
        graphics, _ = fake_frameworks
        graphics.idle_error = RuntimeError("synthetic failure")
        assert presence.system_idle_seconds() is None

    def test_returns_none_when_framework_load_fails(self, monkeypatch):
        def broken_loader(name):
            raise OSError(f"no framework {name}")

        monkeypatch.setattr(presence, "_core_graphics", None)
        monkeypatch.setattr(presence, "_load_framework", broken_loader)
        assert presence.system_idle_seconds() is None


class TestScreenIsLocked:
    def test_true_when_flag_is_set(self, fake_frameworks):
        graphics, foundation = fake_frameworks
        graphics.dictionary = 1234
        assert presence.screen_is_locked() is True
        assert foundation.boolean_calls == 1

    def test_false_when_boolean_value_is_false(self, fake_frameworks):
        graphics, foundation = fake_frameworks
        graphics.dictionary = 1234
        foundation.boolean_value = False
        assert presence.screen_is_locked() is False

    def test_false_when_key_is_missing(self, fake_frameworks):
        graphics, foundation = fake_frameworks
        graphics.dictionary = 1234
        foundation.value = None
        assert presence.screen_is_locked() is False
        assert foundation.boolean_calls == 0

    def test_false_when_session_dictionary_is_missing(self, fake_frameworks):
        graphics, foundation = fake_frameworks
        graphics.dictionary = None
        assert presence.screen_is_locked() is False
        assert foundation.lookup_keys == []

    def test_looks_up_cf_string_key_with_utf8_encoding(self, fake_frameworks):
        graphics, foundation = fake_frameworks
        graphics.dictionary = 1234
        presence.screen_is_locked()
        assert foundation.created_strings == [(None, b"CGSSessionScreenIsLocked", 0x08000100)]
        assert foundation.lookup_keys == ["key-ref-1"]

    def test_releases_session_dictionary_even_when_key_is_missing(self, fake_frameworks):
        graphics, foundation = fake_frameworks
        graphics.dictionary = 1234
        foundation.value = None
        presence.screen_is_locked()
        assert foundation.released == [1234]

    def test_false_when_session_call_fails(self, fake_frameworks):
        graphics, _ = fake_frameworks
        graphics.session_error = RuntimeError("synthetic failure")
        assert presence.screen_is_locked() is False

    def test_false_when_framework_load_fails(self, monkeypatch):
        def broken_loader(name):
            raise OSError(f"no framework {name}")

        monkeypatch.setattr(presence, "_core_graphics", None)
        monkeypatch.setattr(presence, "_core_foundation", None)
        monkeypatch.setattr(presence, "_locked_key_ref", None)
        monkeypatch.setattr(presence, "_load_framework", broken_loader)
        assert presence.screen_is_locked() is False
