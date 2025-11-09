from waitress import serve
import importlib.util, sys

WRAP = r"C:\RUBES\wsgi_wrapper.py"
spec = importlib.util.spec_from_file_location("wsgi_wrapper", WRAP)
mod  = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

serve(mod.application, listen="127.0.0.1:8081")