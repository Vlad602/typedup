#!/usr/bin/env python3
"""Builds the website from Site/ into dist/www/ — plain files for any static hosting.

    python3 Scripts/build-site.py            # a draft: what is not filled in yet is marked on the pages
    python3 Scripts/build-site.py --final    # for publishing: refuses while anything is missing
    python3 Scripts/build-site.py --out DIR

Site/site.json holds every fact the pages repeat — the price, the days of the trial and of
refunds, the addresses, who sells — so that none of them is typed twice. The pages (Site/pages)
and the pieces they share (Site/partials) are HTML with three kinds of marks:

    {{key}}                         a value from site.json, or one worked out here
    {{#if key}} … {{/if}}           kept when the value is set (not empty, not false)
    {{#unless key}} … {{/unless}}   kept when it is not
    {{> name}}                      Site/partials/name.html

What the pages say about the app is checked against the app's own code on every build: the
length of the trial, the address behind "Buy", where the download lives, the oldest macOS, the
apps a call is picked up in. A page that promises what the code does not do stops the build.
"""
import html
import json
import urllib.parse
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SITE = ROOT / "Site"

# What has to be known before the site can go out, and what each is for.
REQUIRED = {
    "support_email": "the address for questions and refunds",
    "seller_name": "who sells the app (a person or a company), for the three texts",
    "seller_country": "where the seller is, for the three texts",
    "governing_law": "the country whose law governs the terms (it follows \"the law of\")",
    "hosting_provider": "who hosts the site and the updates, for the privacy text",
}


def fail(message):
    sys.exit(f"error: {message}")


def code_facts():
    """What the app's own code says — the pages must not say otherwise."""
    license_swift = (ROOT / "Sources/RecorderLogic/License.swift").read_text()
    paths_swift = (ROOT / "Sources/RecorderLogic/AppPaths.swift").read_text()
    sources_swift = (ROOT / "Sources/Recorder/MeetingSources.swift").read_text()
    release_sh = (ROOT / "Scripts/release.sh").read_text()
    release_windows_sh = (ROOT / "Scripts/release-windows.sh").read_text()
    with open(ROOT / "Scripts/Info.plist", "rb") as f:
        info = plistlib.load(f)

    def one(pattern, text, what):
        found = re.search(pattern, text)
        if not found:
            fail(f"can't find {what} in the app's code — has it moved?")
        return found.group(1)

    # Each entry of the registry: its name, and the kind that follows before the next entry begins.
    names = []
    entries = sources_swift.split("MeetingSource(id:")[1:]
    for entry in entries:
        name, kind = re.search(r'name: "([^"]+)"', entry), re.search(r"kind: \.(\w+)", entry)
        if name and kind:
            names.append((name.group(1), kind.group(1)))
    if not names or len(names) != len(entries):
        # The registry is written one way today; if that changes, say so rather than print a wrong list.
        fail("can't read the list of call apps from MeetingSources.swift")
    return {
        "trial_days": int(one(r"static let trialDays = (\d+)", license_swift, "the trial's length")),
        "buy_page": one(r'static let buyPage = URL\(string: "([^"]+)"\)', license_swift, "the Buy address"),
        "release_list": one(r'static let releaseList = URL\(string: "([^"]+)"\)', paths_swift, "the address of the list of releases"),
        "min_macos": str(info["LSMinimumSystemVersion"]).split(".")[0],
        "stable_download": one(r'cp "\$DMG" "\$SITE/([^"]+)"', release_sh, "the download's file name"),
        "windows_download": one(r'cp "\$X64" "\$OUT/([^"$]+)"', release_windows_sh, "the Windows download's file name"),
        "windows_arm64_download": one(r'cp "\$ARM" "\$OUT/([^"$]+)"', release_windows_sh, "the Windows Arm64 download's file name"),
        "apps": [name for name, kind in names if kind == "app"],
        "browsers": [name for name, kind in names if kind == "browser"],
    }


def check_against_code(settings, facts):
    problems = []
    if settings["trial_days"] != facts["trial_days"]:
        problems.append(f'the trial: site.json says {settings["trial_days"]} days, the app gives {facts["trial_days"]}')
    if f'https://{settings["domain"]}/buy' != facts["buy_page"]:
        problems.append(f'Buy: the app opens {facts["buy_page"]}, the site is {settings["domain"]}')
    host = re.match(r"https://[^/]+/", facts["release_list"]).group(0)
    # Downloads from the page's own host (root-relative): a network that blocks *.pages.dev still gets them
    # from the custom domain. The files are the same deployment under every host.
    if settings["download_url"] != "/" + facts["stable_download"]:
        problems.append(f'the download: site.json has {settings["download_url"]}, releases are put at /{facts["stable_download"]}')
    if settings["windows_download_url"] != "/windows/" + facts["windows_download"]:
        problems.append(f'Windows: site.json has {settings["windows_download_url"]}, releases are put at /windows/{facts["windows_download"]}')
    if settings["windows_arm64_download_url"] != "/windows/" + facts["windows_arm64_download"]:
        problems.append(f'Windows Arm64: site.json has {settings["windows_arm64_download_url"]}, releases are put at /windows/{facts["windows_arm64_download"]}')
    if settings["min_macos"] != facts["min_macos"]:
        problems.append(f'macOS: site.json says {settings["min_macos"]}, the app needs {facts["min_macos"]}')
    if problems:
        fail("the site says what the app does not do:\n  - " + "\n  - ".join(problems))


def listed(names):
    """Slack, Zoom and Teams"""
    return names[0] if len(names) == 1 else ", ".join(names[:-1]) + " and " + names[-1]


def render(text, values, partials, missing):
    def inline_partials(s, depth=0):
        if depth > 5:
            fail("partials include each other in a circle")
        def inc(match):
            name = match.group(1)
            if name not in partials:
                fail(f"no partial named {name}")
            return inline_partials(partials[name], depth + 1)
        return re.sub(r"\{\{>\s*([\w-]+)\s*\}\}", inc, s)

    text = inline_partials(text)

    def block(match):
        kind, key, body = match.group(1), match.group(2), match.group(3)
        if key not in values:
            fail(f"{{{{#{kind} {key}}}}}: no such value")
        return body if bool(values[key]) == (kind == "if") else ""

    # Innermost first, so a block may sit inside another.
    pattern = re.compile(r"\{\{#(if|unless) ([\w-]+)\}\}((?:(?!\{\{#(?:if|unless) ).)*?)\{\{/\1\}\}", re.S)
    while True:
        text, count = pattern.subn(block, text)
        if count == 0:
            break

    def value(match):
        key = match.group(1)
        if key not in values:
            fail(f"{{{{{key}}}}}: no such value")
        if values[key] in ("", None):
            missing.add(key)
            return f'<mark class="todo">[{html.escape(key.replace("_", " "))}: to be filled in]</mark>'
        return html.escape(str(values[key]), quote=True)

    return re.sub(r"\{\{([\w-]+)\}\}", value, text)


def main():
    args = sys.argv[1:]
    final = "--final" in args
    out = pathlib.Path(args[args.index("--out") + 1]).resolve() if "--out" in args else ROOT / "dist/www"

    settings = json.loads((SITE / "site.json").read_text())
    # Asked for, never assumed: a missing switch must not put the sale site in front of the team.
    if not isinstance(settings.get("selling"), bool):
        fail('Site/site.json needs "selling": true (the sale site) or false (the team edition)')
    selling = settings["selling"]
    facts = code_facts()
    check_against_code(settings, facts)
    required = REQUIRED if selling else {k: v for k, v in REQUIRED.items() if k not in ("support_email", "seller_name", "seller_country", "governing_law")}
    empty = [key for key in required if not settings.get(key)]
    if final and empty:
        fail("not ready to publish — fill in Site/site.json:\n" + "\n".join(f"  - {key}: {required[key]}" for key in empty))

    values = dict(settings)
    values.update({
        "selling": selling,
        "apps": listed(facts["apps"]),
        "browsers": listed(facts["browsers"]),
        "year": "2026",
        "draft": not final if selling else False,
        "updates_host": urllib.parse.urlsplit(facts["release_list"]).netloc,
        "on_sale": bool(settings["store_url"]),
        # For a phone, where a Mac or Windows app does not download: a letter to oneself with the address in it,
        # written in the phone's own mail app — nothing is sent by the site.
        "mail_link": "mailto:?subject=" + urllib.parse.quote(f'{settings["name"]} for Mac and Windows')
                     + "&body=" + urllib.parse.quote(f'https://{settings["domain"]}/', safe=""),
    })
    partials = {p.stem: p.read_text() for p in sorted((SITE / "partials").glob("*.html"))}

    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    shutil.copytree(SITE / "assets", out / "assets")
    # The icon: the app's own, in the sizes a page needs.
    iconset = ROOT / "Resources/AppIcon.iconset"
    for source, name in [("icon_32x32.png", "favicon.png"), ("icon_128x128@2x.png", "icon.png"), ("icon_512x512.png", "icon-512.png")]:
        shutil.copy(iconset / source, out / "assets" / name)
    subprocess.run(["sips", "-z", "180", "180", str(iconset / "icon_512x512.png"), "--out", str(out / "assets/touch-icon.png")],
                   check=True, capture_output=True)

    missing = set()
    pages = sorted((SITE / "pages").glob("*.html"))
    if not selling:
        pages = [p for p in pages if p.stem not in ("buy", "terms", "refunds")]
    for page in pages:
        # index.html stays at the top; every other page gets a folder, so its address has no ".html".
        # 404.html is what a host shows for any address that leads nowhere: at the top, under that
        # very name, with links that start from the top — it can be shown at any depth.
        if page.stem in ("index", "404"):
            target = out / f"{page.stem}.html"
        else:
            target = out / page.stem / "index.html"
        target.parent.mkdir(parents=True, exist_ok=True)
        page_values = dict(values, root={"index": "./", "404": "/"}.get(page.stem, "../"), page=page.stem)
        target.write_text(render(page.read_text(), page_values, partials, missing))

    if not selling:
        unfilled = [str(p.relative_to(out)) for p in out.rglob("*.html") if "to be filled in" in p.read_text()]
        if unfilled:
            fail("unfilled-value marker ('to be filled in') in team edition: " + ", ".join(unfilled))

    # Every link between the pages leads somewhere — and every picture is there, the dark-theme
    # ones named in `srcset` included.
    broken = []
    # The downloads are not part of the site: Scripts/publish.sh puts them up beside it, from dist/site.
    downloads = {settings["download_url"], settings["windows_download_url"], settings["windows_arm64_download_url"]}
    for built in out.rglob("*.html"):
        html = built.read_text()
        links = re.findall(r'(?:href|src)="([^"#]+)(?:#[^"]*)?"', html)
        for srcset in re.findall(r'srcset="([^"]+)"', html):
            links += [part.strip().split()[0] for part in srcset.split(",") if part.strip()]
        for link in links:
            if re.match(r"(https?:|mailto:)", link) or link in downloads:
                continue
            target = (out / link.lstrip("/")).resolve() if link.startswith("/") else (built.parent / link).resolve()
            if target.is_dir():
                target = target / "index.html"
            if not target.exists():
                broken.append(f"{built.relative_to(out)} → {link}")
    if broken:
        fail("links that lead nowhere:\n  - " + "\n  - ".join(broken))
    leftovers = [str(p.relative_to(out)) for p in out.rglob("*.html") if "{{" in p.read_text()]
    if leftovers:
        fail("marks left unrendered in: " + ", ".join(leftovers))

    # Search engines: a draft is nobody's business; the real site names its pages.
    address = f'https://{settings["domain"]}'
    if final:
        listed_pages = ["", "privacy/", "terms/", "refunds/"] if selling else ["", "privacy/"]
        (out / "sitemap.xml").write_text(
            '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
            + "".join(f"  <url><loc>{address}/{page}</loc></url>\n" for page in listed_pages) + "</urlset>\n")
        (out / "robots.txt").write_text(f"User-agent: *\nAllow: /\nSitemap: {address}/sitemap.xml\n")
    else:
        (out / "robots.txt").write_text("User-agent: *\nDisallow: /\n")

    kind = "team" if not selling else ("final" if final else "draft")
    print(f"{kind} site: {out}  ({len(pages)} pages)")
    if selling and not settings["store_url"]:
        print("not on sale: store_url is empty, so /buy says \"not on sale yet\" (set it to the product's page at the store)")
    if missing:
        print("not filled in yet (Site/site.json):")
        for key in sorted(missing):
            print(f"  - {key}: {REQUIRED.get(key, '')}")
    print(f"picked up from the app's code: {facts['trial_days']}-day trial; calls in {listed(facts['apps'])}; browsers: {listed(facts['browsers'])}")


if __name__ == "__main__":
    main()
