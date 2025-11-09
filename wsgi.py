import json
from orchestrator.app import app as rubes
from werkzeug.wrappers import Request, Response

def application(environ, start_response):
    req = Request(environ)
    if req.path == "/":
        routes = []
        for r in rubes.url_map.iter_rules():
            routes.append({"rule": str(r), "methods": sorted(list(r.methods))})
        body = json.dumps({"routes": routes}, indent=2).encode("utf-8")
        resp = Response(body, mimetype="application/json")
        return resp(environ, start_response)
    # fall-through: hand off to your real Flask app
    return rubes.wsgi_app(environ, start_response)