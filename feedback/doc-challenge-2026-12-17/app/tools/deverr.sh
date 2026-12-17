#!/bin/sh
# deverr.sh URL -> prints the message of a Lyn dev error page
curl -s "$1" | python3 -c '
import sys,re,html
s=sys.stdin.buffer.read().decode("utf-8","replace")
s=re.sub(r"<style>.*?</style>","",s,flags=re.S)
m=re.search(r"<h1[^>]*>(.*?)</h1>",s,re.S)
print(html.unescape(re.sub(r"<[^>]+>","",m.group(1))).strip() if m else s[:300])'
