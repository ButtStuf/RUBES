from PIL import Image
src = r"C:\RUBES\diamond.bmp"
dst = r"C:\RUBES\diamond.ico"
img = Image.open(src).convert("RGBA")
sizes = [(16,16),(24,24),(32,32),(48,48),(64,64),(128,128),(256,256)]
img.save(dst, sizes=sizes, format="ICO")
print("Wrote", dst)
