#!/usr/bin/env python3
"""Draw the four README banners: dark and light, animated and still.

An iPhone on the left sends packets over Wi-Fi to a Mac on the right. The Mac
shows the picture in a call and the microphone level moves with it. The numbers in
the readout are the real defaults: ports, Bonjour types, resolution and bitrate.

    python3 assets/make-banner.py
"""
from pathlib import Path

OUT = Path(__file__).resolve().parent
W, H = 1200, 420
DUR = 2.4  # seconds for one packet to cross

THEMES = {
    "dark": dict(
        bg="#0A1130", panel="#121C45", line="#2B3770", text="#EEF1F8", muted="#8F98BD",
        accent="#3FD3B0", accent2="#6E9BFF", body="#D9E1F5", screen="#0E1638",
        person="#2C3B78", skin="#C9D2F2"),
    "light": dict(
        bg="#F4F7FB", panel="#FFFFFF", line="#C7D3E6", text="#0E1733", muted="#5A6585",
        accent="#11A585", accent2="#2F63E0", body="#1B2550", screen="#E3EAF7",
        person="#B9C6E4", skin="#7F8DB5"),
}

PATH_Y = (150, 190)  # two lanes: camera and microphone


def phone(c):
    return f"""
<g transform="translate(120 60)">
  <rect x="0" y="0" width="150" height="270" rx="28" fill="{c['body']}"/>
  <rect x="9" y="9" width="132" height="252" rx="21" fill="{c['screen']}"/>
  <rect x="50" y="18" width="50" height="12" rx="6" fill="{c['body']}"/>
  <circle cx="75" cy="120" r="34" fill="{c['panel']}" stroke="{c['accent2']}" stroke-width="5"/>
  <circle cx="75" cy="120" r="16" fill="{c['accent2']}" opacity="0.8"/>
  <circle cx="68" cy="113" r="5" fill="#FFFFFF" opacity="0.9"/>
  <rect x="25" y="214" width="100" height="26" rx="13" fill="{c['accent']}"/>
  <text x="75" y="232" text-anchor="middle" class="btn">Start</text>
</g>"""


def mac(c, animated):
    bars = []
    heights = [8, 14, 22, 12, 18, 10, 15]
    for i, h in enumerate(heights):
        x = 1010 + i * 8
        anim = ""
        if animated:
            vals = ";".join(str(v) for v in (h, max(4, h // 3), h + 6, h))
            ys = ";".join(str(258 - v) for v in (h, max(4, h // 3), h + 6, h))
            anim = (f'<animate attributeName="height" values="{vals}" dur="{0.9 + i * 0.13:.2f}s" repeatCount="indefinite"/>'
                    f'<animate attributeName="y" values="{ys}" dur="{0.9 + i * 0.13:.2f}s" repeatCount="indefinite"/>')
        bars.append(f'<rect x="{x}" y="{258 - h}" width="5" height="{h}" rx="2" fill="{c["accent"]}">{anim}</rect>')
    return f"""
<g>
  <rect x="770" y="70" width="320" height="210" rx="16" fill="{c['body']}"/>
  <rect x="782" y="82" width="296" height="186" rx="8" fill="{c['screen']}"/>
  <circle cx="930" cy="150" r="30" fill="{c['skin']}"/>
  <path d="M870 268 C 870 205, 990 205, 990 268 Z" fill="{c['person']}"/>
  <rect x="794" y="94" width="92" height="22" rx="11" fill="{c['panel']}"/>
  <circle cx="808" cy="105" r="5" fill="#FF5A5F"/>
  <text x="818" y="110" class="chip">iPhone cam</text>
  {''.join(bars)}
  <path d="M740 280 H1120 L1100 298 H760 Z" fill="{c['body']}"/>
</g>"""


def packets(c, animated):
    out = []
    lanes = [(PATH_Y[0], c["accent2"], 0.0), (PATH_Y[1], c["accent"], 0.4)]
    for y, color, offset in lanes:
        out.append(f'<line x1="300" y1="{y}" x2="745" y2="{y}" stroke="{c["line"]}" stroke-width="2" stroke-dasharray="4 8"/>')
        for k in range(5):
            begin = offset + k * DUR / 5
            x0 = 300 + (745 - 300) * k / 5
            if animated:
                out.append(
                    f'<rect x="300" y="{y - 6}" width="18" height="12" rx="3" fill="{color}" opacity="0">'
                    f'<animate attributeName="x" values="300;727" dur="{DUR}s" begin="{begin:.2f}s" repeatCount="indefinite"/>'
                    f'<animate attributeName="opacity" values="0;1;1;0" keyTimes="0;0.1;0.85;1" dur="{DUR}s" begin="{begin:.2f}s" repeatCount="indefinite"/>'
                    f'</rect>')
            else:
                out.append(f'<rect x="{x0 + 10:.0f}" y="{y - 6}" width="18" height="12" rx="3" fill="{color}" opacity="{0.35 + 0.13 * k:.2f}"/>')
    out.append(f'<text x="522" y="{PATH_Y[0] - 16}" text-anchor="middle" class="lane">H.264 1080p  _pocketcam._udp</text>')
    out.append(f'<text x="522" y="{PATH_Y[1] + 30}" text-anchor="middle" class="lane">48 kHz mono  _pocketmic._udp</text>')
    return "\n".join(out)


def banner(theme, animated):
    c = THEMES[theme]
    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" aria-labelledby="t d">
<title id="t">pocketcam</title>
<desc id="d">An iPhone sends its camera and microphone over Wi-Fi to a Mac, where they show up as a normal camera and microphone in a call.</desc>
<style>
  .mono {{ font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace; }}
  .title {{ font: 700 46px ui-monospace, SFMono-Regular, Menlo, monospace; fill: {c['text']}; letter-spacing: -0.5px; }}
  .tag {{ font: 21px ui-monospace, SFMono-Regular, Menlo, monospace; fill: {c['muted']}; }}
  .lane {{ font: 600 15px ui-monospace, SFMono-Regular, Menlo, monospace; fill: {c['muted']}; }}
  .chip {{ font: 600 12px ui-monospace, SFMono-Regular, Menlo, monospace; fill: {c['text']}; }}
  .btn {{ font: 700 14px -apple-system, "Helvetica Neue", Arial, sans-serif; fill: #FFFFFF; }}
</style>
<rect width="{W}" height="{H}" fill="{c['bg']}"/>
{phone(c)}
{packets(c, animated)}
{mac(c, animated)}
<line x1="0" y1="338" x2="{W}" y2="338" stroke="{c['line']}" stroke-width="1"/>
<text x="70" y="386" class="title">pocketcam</text>
<text x="350" y="384" class="tag">your iPhone as the camera and microphone of your Mac</text>
</svg>
"""


def main():
    for theme in THEMES:
        (OUT / f"banner-{theme}.svg").write_text(banner(theme, True))
        (OUT / f"banner-{theme}-still.svg").write_text(banner(theme, False))
        print(f"assets/banner-{theme}.svg, assets/banner-{theme}-still.svg")


if __name__ == "__main__":
    main()
