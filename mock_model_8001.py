from flask import Flask, request, jsonify
app = Flask(__name__)

@app.post("/v1/chat/completions")
def chat():
    d=request.get_json(force=True) or {}
    msg=""
    if isinstance(d.get("messages"), list):
        for m in reversed(d["messages"]):
            if m.get("role")=="user":
                msg=m.get("content",""); break
    elif "message" in d:
        msg=d["message"]
    return jsonify({
        "id":"mockcmpl_1","object":"chat.completion",
        "choices":[{"index":0,"message":{"role":"assistant","content":f"Echo: {msg}"},
                    "finish_reason":"stop"}],
        "model":"mock-8001"
    })
if __name__=="__main__":
    app.run("127.0.0.1",8001)
