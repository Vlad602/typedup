// Text to the clipboard, for "Copy text" (main.js) and "Copy Setup Command" (settings.js). The old way
// if the clipboard API says no; the focus goes back where it was.
const copy = async (text) => {
    try {
        await navigator.clipboard.writeText(text);
    } catch {
        const area = Object.assign(document.createElement('textarea'), { value: text }), was = document.activeElement;
        document.body.append(area);
        area.select();
        const done = document.execCommand('copy');
        area.remove();
        was?.focus();
        if (!done) throw new Error('the clipboard said no');
    }
};
