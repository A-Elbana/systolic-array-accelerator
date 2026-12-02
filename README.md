# systolic-array-accelerator

A systolic-array accelerator for 2D convolution, taken from RTL to GDS in the sky130 process.

## Testing an RTL module

From the repository root, compile a module's testbench with Icarus Verilog and run it with `vvp`:

```sh
iverilog -g2005 -o <module> tb/tb_<module>.v -f rtl/files.f
vvp <module> > <module>.log
```

Replace each `<module>` placeholder with the module name. Use its matching testbench at `tb/tb_<module>.v`. The RTL file list includes the module dependencies.
