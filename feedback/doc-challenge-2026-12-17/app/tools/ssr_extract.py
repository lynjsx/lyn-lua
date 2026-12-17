import re,html,sys,json
s=open(sys.argv[1],'rb').read().decode('utf-8','backslashreplace')
out={}
for id_ in sys.argv[2:]:
    m=re.search(r'<(pre|span|p|div)[^>]* id="%s"[^>]*>(.*?)</\1>'%id_, s, re.S) or re.search(r'<(pre|span|p|div) id="%s"[^>]*>(.*?)</\1>'%id_, s, re.S)
    out[id_]=html.unescape(m.group(2)) if m else None
print(json.dumps(out, ensure_ascii=False, indent=1))
