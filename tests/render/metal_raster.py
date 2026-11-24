"""Native Metal ABI checks. Run after tools/build_metal.sh."""
import ctypes as c
from pathlib import Path
import struct
lib = c.CDLL(str(Path('build/metal/libdrive_metal.dylib').resolve()))
render = lib.drive_metal_raster
render.argtypes = [c.c_int, c.c_int, c.POINTER(c.c_float), c.POINTER(c.c_int), c.c_int, c.c_int, c.POINTER(c.c_uint), c.POINTER(c.c_float), c.POINTER(c.c_ubyte), c.POINTER(c.c_float), c.POINTER(c.c_uint), c.POINTER(c.c_float), c.POINTER(c.c_float)]
render.restype = c.c_int
fog = (c.c_float * (8192 * 3))()
params = (c.c_float * 6)(1, 1, 0, 0, 0, 0.3)
detail_table = (c.c_uint * (512 * 512))()
detail_params = (c.c_float * 24)(3, 16, 16, 0, 0, 0, 0, 0, 1, 0, 1, 0, 1, 0, 0, 8191/20000)
def triangle(depth, color, cls=0, fade=0):
    b = bytearray(64)
    for i, (x, y) in enumerate(((0, 0), (16, 0), (0, 16))):
        struct.pack_into('fffI', b, i * 16, x, y, depth, color)
    struct.pack_into('iiii', b, 48, 0, 16, fade, cls)
    return b

def draw(tris, w=16, h=16, detail=0):
    params[1] = detail
    raw = (c.c_float * (16 * len(tris))).from_buffer_copy(b''.join(tris))
    counts = (c.c_int * 16)(len(tris))
    color, depth = (c.c_uint * (w*h))(), (c.c_float * (w*h))()
    cls = (c.c_ubyte * (w*h))(*([165] * (w*h)))
    assert render(w,h,raw,counts,1,len(tris),color,depth,cls,fog,detail_table,params,detail_params) >= 1
    return color, depth, cls
near = triangle(0.5, 255, 1)
far = triangle(0.1, 65280)
for tris in ([near, far], [far, near]):
    colors, depths, classes = draw(tris)
    assert colors[2*16+2] & 0xffffff == 255
    assert abs(depths[2*16+2] - 0.5) < 1e-6
    assert classes[2*16+2] == 165, 'detail-disabled frame skips class output'
    assert depths[15*16+15] == 0
colors, depths, classes = draw([triangle(0.5,255,0,1)])
assert all(d == 0 for d in depths), 'zero coverage Bayer threshold'
colors, depths, classes = draw([near],32,24)
assert abs(depths[2*32+2] - 0.5) < 1e-6, 'resized targets'
colors, depths, classes = draw([near], detail=0)
assert abs(depths[2*16+2] - 0.5) < 1e-6, 'depth output with detail disabled'
assert classes[2*16+2] == 165, 'detail disabled leaves the class buffer unchanged'
for material_class in range(1, 8):
    colors, _, classes = draw([triangle(0.5,255,material_class)], detail=1)
    assert (colors[2*16+2] & 255) < 255, f'Metal detail shades material class {material_class}'
    assert classes[2*16+2] == 165, 'GPU material shading avoids a class-buffer readback'
params[1] = 1
gradient = triangle(0.5, 255)
struct.pack_into('I', gradient, 28, 65280)
struct.pack_into('I', gradient, 44, 16711680)
colors, _, _ = draw([gradient])
rgb = colors[2*16+2]
assert tuple((rgb >> shift) & 255 for shift in (0,8,16)) == (175,39,39), 'screen-space interpolation'
scale = lib.drive_metal_scale
scale.argtypes = [c.POINTER(c.c_uint), c.c_int, c.c_int, c.c_int, c.c_int]
scale.restype = c.POINTER(c.c_ubyte)
is_scale_output = lib.drive_metal_is_scale_output
is_scale_output.argtypes = [c.POINTER(c.c_ubyte), c.c_int, c.c_int]
is_scale_output.restype = c.c_int
scale_src = (c.c_uint * 4)(0x00000000, 0x000000ff, 0x0000ff00, 0x00ff0000)
scale_rgb = scale(scale_src, 2, 2, 4, 4)
assert bool(scale_rgb), 'Metal scale output allocated'
sync_scale_pixels = bytes(scale_rgb[:4 * 4 * 3])
assert is_scale_output(scale_rgb, 4, 4) == 1, 'presenter can use the resolved shared buffer directly'
assert is_scale_output(scale_rgb, 2, 4) == 0, 'direct buffer path checks output dimensions'
copied_rgb = (c.c_ubyte * (4 * 4 * 3))()
assert is_scale_output(copied_rgb, 4, 4) == 0, 'other RGB sources keep the buffered presenter path'
set_scale_async = lib.drive_metal_set_scale_async
set_scale_async.argtypes = [c.c_int]
wait_scale = lib.drive_metal_scale_wait
wait_scale.argtypes = []
set_scale_async(1)
async_scale_rgb = scale(scale_src, 2, 2, 4, 4)
assert bool(async_scale_rgb), 'async Metal scale output allocated'
wait_scale()
assert bytes(async_scale_rgb[:4 * 4 * 3]) == sync_scale_pixels, 'async Metal scale matches synchronous output'
set_scale_async(0)
for i in range(len(fog)):
    fog[i] = 1
params[2], params[3], params[4] = 20, 40, 60
colors, _, _ = draw([near])
assert colors[2*16+2] & 0xffffff == 20 | (40 << 8) | (60 << 16), 'RGB fog'
print('PASS Metal raster and detail, synchronous and asynchronous scale equality, direct-present buffer selection')
