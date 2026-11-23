#!/usr/bin/env python3
"""Render a weekly backup notification as HTML and readable plain text."""

import argparse
import html
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--status", choices=("success", "failure"), required=True)
    parser.add_argument("--subject", required=True)
    parser.add_argument("--message", required=True)
    parser.add_argument("--host", required=True)
    parser.add_argument("--html-out", required=True, type=Path)
    args = parser.parse_args()

    failed = args.status == "failure"
    label = "ACTION NEEDED" if failed else "BACKUP COMPLETE"
    color = "#b42318" if failed else "#16803c"
    background = "#fdecea" if failed else "#e8f5ec"
    safe_subject = html.escape(args.subject)
    safe_host = html.escape(args.host)
    safe_message = html.escape(args.message)
    report = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>{safe_subject}</title></head>
<body style="margin:0;padding:0;background:#f3f5f7;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Arial,sans-serif;">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background:#f3f5f7;padding:18px 8px;"><tr><td align="center">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:560px;background:#fff;border-radius:12px;overflow:hidden;">
<tr><td style="background:#172b4d;padding:22px 20px;color:#fff;"><div style="font-size:20px;font-weight:700;">Homelab Infrastructure</div><div style="font-size:13px;color:#d7e1ef;margin-top:4px;">Weekly Backup Report &nbsp;·&nbsp; {safe_host}</div></td></tr>
<tr><td style="padding:20px;"><div style="display:inline-block;background:{background};color:{color};padding:7px 12px;border-radius:16px;font-size:12px;font-weight:700;letter-spacing:.3px;">{label}</div>
<h2 style="font-size:18px;color:#202a35;margin:16px 0 12px;">{safe_subject}</h2>
<div style="font-size:14px;line-height:1.65;color:#344054;white-space:pre-wrap;">{safe_message}</div></td></tr>
<tr><td style="background:#f7f9fb;padding:14px 20px;font-size:11px;color:#667085;line-height:1.5;">Automated weekly backup notification from {safe_host}.</td></tr>
</table></td></tr></table></body></html>"""
    args.html_out.write_text(report, encoding="utf-8")


if __name__ == "__main__":
    main()
