// Settings' "Microphone (your voice)" and its "Test" (src/microphone.rs). The list is asked for afresh
// each time the window is opened or shown again: a microphone plugged in since is there.
(() => {
    const { invoke } = window.__TAURI__.core;
    const { listen } = window.__TAURI__.event;
    const picker = document.getElementById('microphone');
    const meter = document.getElementById('microphone-level');
    const button = document.getElementById('microphone-test');
    const error = document.getElementById('microphone-error');
    const DEFAULT = '';

    function option(value, text) {
        const o = document.createElement('option');
        o.value = value;
        o.textContent = text;
        return o;
    }

    async function draw() {
        try {
            const m = await invoke('microphones');
            const options = [option(DEFAULT, 'System default'), ...m.devices.map((d) => option(d.id, d.name))];
            // A saved device not connected now stays chosen, said so (as on the Mac).
            if (m.selected && !m.devices.some((d) => d.id === m.selected)) {
                options.push(option(m.selected, 'Saved device (currently unavailable)'));
            }
            picker.replaceChildren(...options);
            picker.value = m.selected ?? DEFAULT;
        } catch (e) {
            show(`The microphones could not be listed: ${e}`);
        }
    }

    function show(text) {
        error.textContent = text || '';
        error.hidden = !text;
    }

    function testing(on) {
        button.setAttribute('aria-pressed', String(on));
        button.textContent = on ? 'Stop' : 'Test';
        meter.hidden = !on;
        meter.value = 0;
    }

    const selected = () => picker.value || null;

    picker.addEventListener('change', async () => {
        show('');
        if (button.getAttribute('aria-pressed') === 'true') {
            await invoke('test_microphone', { id: selected() }).catch((e) => { show(String(e)); testing(false); });
        }
        invoke('set_microphone', { id: selected() }).catch((e) => show(String(e))).finally(draw);
    });

    button.addEventListener('click', () => {
        show('');
        if (button.getAttribute('aria-pressed') === 'true') {
            invoke('stop_microphone_test');
            testing(false);
            return;
        }
        testing(true);
        invoke('test_microphone', { id: selected() }).catch((e) => { show(String(e)); testing(false); });
    });

    listen('microphone-level', (e) => { meter.value = e.payload; });
    listen('microphone-test-ended', (e) => { testing(false); if (e.payload) show(e.payload); });
    // Closing the window only hides it: the test stops, and the list is fresh when it shows again.
    document.addEventListener('visibilitychange', () => {
        if (document.hidden) {
            invoke('stop_microphone_test');
            testing(false);
        } else {
            draw();
        }
    });
    draw();
})();
