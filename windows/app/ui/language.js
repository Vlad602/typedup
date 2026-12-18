// The app's language (src/settings.rs, sentences in core/src/strings.json). The page is written in
// English; this puts its words into the language in use before anything is shown (style.css hides the
// page until then), and gives the scripts `t` for what they say themselves.
// Another language chosen: the page is drawn again from its English. (Listening first: a choice made
// while this page loads is not missed.)
await window.__TAURI__.event.listen('language-changed', () => location.reload()).catch(() => {});
const { code, words } = await window.__TAURI__.core.invoke('language').catch(() => ({ code: 'en', words: {} }));

export const lang = code;
// "Older than {} days" with its values in place; a sentence with no translation stays in English.
export const t = (english, ...values) =>
    (words[english] ?? english).split('{}').reduce((text, part, i) => text + values[i - 1] + part);

document.documentElement.lang = code;
const texts = document.createTreeWalker(document.documentElement, NodeFilter.SHOW_TEXT);
while (texts.nextNode()) {
    const node = texts.currentNode, english = node.data.trim();
    if (words[english]) node.data = node.data.replace(english, () => words[english]);
}
for (const name of ['aria-label', 'title', 'placeholder'])
    for (const element of document.querySelectorAll(`[${name}]`)) element.setAttribute(name, t(element.getAttribute(name)));
document.documentElement.dataset.ready = '';
