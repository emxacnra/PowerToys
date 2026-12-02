// Copyright (c) Microsoft Corporation
// The Microsoft Corporation licenses this file to you under the MIT license.
// See the LICENSE file in the project root for more information.

using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using ManagedCommon;
using Microsoft.PowerToys.Settings.UI.Library;

namespace PowerDisplay.Helpers
{
    /// <summary>
    /// Service for handling hotkey registration in-process.
    /// Uses RegisterHotKey Win32 API instead of Runner's centralized mechanism
    /// to avoid IPC timing issues (CmdPal pattern).
    /// </summary>
    internal sealed partial class HotkeyService : IDisposable
    {
        private const int ActivationHotkeyId = 9001;
        private const int IncreaseBrightnessHotkeyId = 9002;
        private const int DecreaseBrightnessHotkeyId = 9003;
        private const int CycleInputSourceHotkeyId = 9004;

        private readonly SettingsUtils _settingsUtils;
        private readonly Action _toggleAction;
        private readonly Action _increaseBrightnessAction;
        private readonly Action _decreaseBrightnessAction;
        private readonly Action _cycleInputSourceAction;
        private readonly HashSet<int> _registeredIds = new();

        private nint _hwnd;
        private bool _disposed;

        public HotkeyService(
            SettingsUtils settingsUtils,
            Action toggleAction,
            Action increaseBrightnessAction,
            Action decreaseBrightnessAction,
            Action cycleInputSourceAction)
        {
            _settingsUtils = settingsUtils;
            _toggleAction = toggleAction;
            _increaseBrightnessAction = increaseBrightnessAction;
            _decreaseBrightnessAction = decreaseBrightnessAction;
            _cycleInputSourceAction = cycleInputSourceAction;
        }

        /// <summary>
        /// Initialize the hotkey service with a window handle.
        /// Must be called after window is created and WndProcService is attached.
        /// </summary>
        public void Initialize(nint hwnd)
        {
            _hwnd = hwnd;
            ReloadSettings();
        }

        /// <summary>
        /// Handle WM_HOTKEY messages. Called by WndProcService.
        /// </summary>
        /// <returns>True if the message was handled.</returns>
        public bool HandleMessage(uint uMsg, nuint wParam)
        {
            if (uMsg != WmHotkey)
            {
                return false;
            }

            Action? action = (int)wParam switch
            {
                ActivationHotkeyId => _toggleAction,
                IncreaseBrightnessHotkeyId => _increaseBrightnessAction,
                DecreaseBrightnessHotkeyId => _decreaseBrightnessAction,
                CycleInputSourceHotkeyId => _cycleInputSourceAction,
                _ => null,
            };

            if (action == null)
            {
                return false;
            }

            try
            {
                action.Invoke();
            }
            catch (Exception ex)
            {
                Logger.LogError($"[HotkeyService] Hotkey action failed: {ex.Message}");
            }

            return true;
        }

        /// <summary>
        /// Reload settings and re-register hotkeys.
        /// Call this when settings change.
        /// </summary>
        public void ReloadSettings()
        {
            UnregisterAllHotkeys();

            var settings = _settingsUtils.GetSettingsOrDefault<PowerDisplaySettings>(PowerDisplaySettings.ModuleName);
            var props = settings?.Properties;
            if (props == null)
            {
                return;
            }

            var seen = new HashSet<(uint Modifiers, uint Code)>();
            TryRegister(ActivationHotkeyId, props.ActivationShortcut, noRepeat: true, seen);
            TryRegister(IncreaseBrightnessHotkeyId, props.IncreaseBrightnessShortcut, noRepeat: false, seen);
            TryRegister(DecreaseBrightnessHotkeyId, props.DecreaseBrightnessShortcut, noRepeat: false, seen);
            TryRegister(CycleInputSourceHotkeyId, props.CycleInputSourceShortcut, noRepeat: true, seen);
        }

        private void TryRegister(int id, HotkeySettings? hotkey, bool noRepeat, HashSet<(uint Modifiers, uint Code)> seen)
        {
            if (hotkey == null || !hotkey.IsValid() || _hwnd == 0)
            {
                return;
            }

            uint modifiers = (noRepeat ? ModNoRepeat : 0)
                | (hotkey.Win ? ModWin : 0)
                | (hotkey.Ctrl ? ModControl : 0)
                | (hotkey.Alt ? ModAlt : 0)
                | (hotkey.Shift ? ModShift : 0);

            if (!seen.Add((modifiers & ~ModNoRepeat, (uint)hotkey.Code)))
            {
                Logger.LogWarning($"[HotkeyService] Skipping duplicate hotkey {hotkey} for id={id}");
                return;
            }

            if (RegisterHotKeyNative(_hwnd, id, modifiers, (uint)hotkey.Code))
            {
                _registeredIds.Add(id);
            }
            else
            {
                Logger.LogError($"[HotkeyService] Failed to register hotkey {hotkey} (id={id}), error={Marshal.GetLastWin32Error()}");
            }
        }

        private void UnregisterAllHotkeys()
        {
            if (_hwnd == 0 || _registeredIds.Count == 0)
            {
                return;
            }

            foreach (var id in _registeredIds)
            {
                if (!UnregisterHotKeyNative(_hwnd, id))
                {
                    var error = Marshal.GetLastWin32Error();
                    Logger.LogWarning($"[HotkeyService] Failed to unregister hotkey id={id}, error={error}");
                }
            }

            _registeredIds.Clear();
        }

        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }

            UnregisterAllHotkeys();
            _disposed = true;
        }

        // P/Invoke constants
        private const uint WmHotkey = 0x0312;

        // HOT_KEY_MODIFIERS flags
        private const uint ModAlt = 0x0001;
        private const uint ModControl = 0x0002;
        private const uint ModShift = 0x0004;
        private const uint ModWin = 0x0008;
        private const uint ModNoRepeat = 0x4000;

        [LibraryImport("user32.dll", EntryPoint = "RegisterHotKey", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static partial bool RegisterHotKeyNative(nint hWnd, int id, uint fsModifiers, uint vk);

        [LibraryImport("user32.dll", EntryPoint = "UnregisterHotKey", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static partial bool UnregisterHotKeyNative(nint hWnd, int id);
    }
}
