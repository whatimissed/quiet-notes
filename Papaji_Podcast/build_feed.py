#!/usr/bin/env python3
import json
import os
import re
import subprocess
from xml.sax.saxutils import escape

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(BASE_DIR, "config.json")
FEED_PATH = os.path.join(BASE_DIR, "feed.xml")


def get_duration_hms(audio_path: str) -> str:
    try:
        out = subprocess.check_output(["afinfo", audio_path], text=True, stderr=subprocess.DEVNULL)
        m = re.search(r"estimated duration:\s*([0-9.]+)\s*sec", out)
        if m:
            secs = int(round(float(m.group(1))))
            h, rem = divmod(secs, 3600)
            mi, s = divmod(rem, 60)
            return f"{h:02d}:{mi:02d}:{s:02d}"
    except Exception:
        pass
    return "00:00:00"


def main():
    with open(CONFIG_PATH, "r", encoding="utf-8") as f:
        cfg = json.load(f)

    base_url = cfg["base_url"].rstrip("/")
    cover_url = f"{base_url}/{cfg['cover']}"

    items_xml = []
    for idx, ep in enumerate(cfg["episodes"], start=1):
        ep_id = ep["id"]
        audio_rel = f"episodes/{ep_id}.m4a"
        audio_abs = os.path.join(BASE_DIR, audio_rel)
        if not os.path.exists(audio_abs):
            print(f"⚠️  跳过 {ep_id}：找不到 {audio_rel}")
            continue

        file_size = os.path.getsize(audio_abs)
        duration = get_duration_hms(audio_abs)
        audio_url = f"{base_url}/{audio_rel}"

        notes_path = os.path.join(BASE_DIR, "notes", f"{ep_id}.txt")
        if os.path.exists(notes_path):
            with open(notes_path, "r", encoding="utf-8") as nf:
                notes_text = nf.read().strip()
        else:
            notes_text = ep.get("summary", ep["title"])

        html_notes = "<p>" + escape(notes_text).replace("\n\n", "</p><p>").replace("\n", "<br/>") + "</p>"
        short_desc = escape(notes_text[:280] + ("..." if len(notes_text) > 280 else ""))

        item = f"""    <item>
      <title>{escape(ep['title'])}</title>
      <guid isPermaLink="false">papaji-wake-up-and-roar-{escape(ep_id)}</guid>
      <pubDate>{escape(ep['pub_date'])}</pubDate>
      <enclosure url="{escape(audio_url)}" length="{file_size}" type="audio/mp4" />
      <itunes:duration>{duration}</itunes:duration>
      <itunes:episode>{idx}</itunes:episode>
      <itunes:explicit>false</itunes:explicit>
      <description>{short_desc}</description>
      <content:encoded><![CDATA[{html_notes}]]></content:encoded>
    </item>"""
        items_xml.append(item)

    rss = f"""<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"
     xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
     xmlns:content="http://purl.org/rss/1.0/modules/content/">
  <channel>
    <title>{escape(cfg['title'])}</title>
    <link>{escape(base_url)}</link>
    <language>{escape(cfg['language'])}</language>
    <itunes:author>{escape(cfg['author'])}</itunes:author>
    <itunes:subtitle>{escape(cfg['subtitle'])}</itunes:subtitle>
    <description>{escape(cfg['description'])}</description>
    <itunes:image href="{escape(cover_url)}" />
    <itunes:explicit>false</itunes:explicit>
    <itunes:block>yes</itunes:block>
    <itunes:type>serial</itunes:type>
{chr(10).join(items_xml)}
  </channel>
</rss>
"""
    with open(FEED_PATH, "w", encoding="utf-8") as f:
        f.write(rss)
    print(f"✅ 已生成 {FEED_PATH}（共 {len(items_xml)} 集）")


if __name__ == "__main__":
    main()
