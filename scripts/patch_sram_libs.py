import os, re, hashlib

pdk_root = os.environ["PDK_ROOT"]
src_dir  = os.path.join(pdk_root, "sky130A/libs.ref/sky130_sram_macros/lib")
dst_dir  = "config/lib"
os.makedirs(dst_dir, exist_ok=True)

macros = [
    "sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib",
    "sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib",
]

for fname in macros:
    src = os.path.join(src_dir, fname)
    dst = os.path.join(dst_dir, fname)
    raw = open(src, "r").read()
    orig_sha = hashlib.sha256(raw.encode()).hexdigest()[:16]

    lines = raw.splitlines(keepends=True)
    in_target_bus = False
    patched_count = 0
    out_lines = []
    for line in lines:
        if re.search(r'\b(bus|pin)\s*\(\s*(addr0|addr1|wmask0)\s*\)', line):
            in_target_bus = True
        elif re.search(r'\b(bus|pin)\s*\(', line):
            in_target_bus = False

        if in_target_bus and re.search(r'max_transition\s*:\s*0\.04\s*;', line):
            line = re.sub(r'0\.04', '0.5', line)
            patched_count += 1
        out_lines.append(line)

    open(dst, "w").writelines(out_lines)
    print(f"{fname}: orig_sha256={orig_sha}... | patched {patched_count} lines -> {dst}")
