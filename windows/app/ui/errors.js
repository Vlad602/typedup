// A script error in this window goes to the app's log (Settings → Help → Diagnostics), as the app's own do.
(() => {
    const send = (message) =>
        window.__TAURI__.core.invoke('plugin:log|log', { level: 5, message, location: location.pathname }).catch(() => {});
    addEventListener('error', (e) => send(`${e.message} (${e.filename}:${e.lineno}:${e.colno})`));
    addEventListener('unhandledrejection', (e) => send(`unhandled: ${e.reason?.stack || e.reason}`));
})();
