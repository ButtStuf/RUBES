import json
try:
    from orchestrator.app import app as rubes
except Exception:
    from app import app as rubes
def application(environ, start_response):
    path = environ.get("PATH_INFO", "/") or "/"
    if path == "/":
        routes=[{"rule":str(r),"methods":sorted(list(r.methods))} for r in rubes.url_map.iter_rules()]
        body=(json.dumps({"hello":"rubes","routes":routes}, indent=2)+"\n").encode("utf-8")
        start_response("200 OK",[("Content-Type","application/json"),("Content-Length",str(len(body)))])
        return [body]
    return rubes.wsgi_app(environ, start_response)
