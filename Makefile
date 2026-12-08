# ============================================================================
# Makefile -- build, simulate and verify the antiphase sampler
#
#   make sim       run the self-checking test bench (7 scenarios)
#   make waves     render docs/waveforms/*.png from the captured traces
#   make boundary  print the rate-switch boundary report
#   make synth     Yosys synthesis + latch proof for the default config
#   make sweep     synthesis + latch proof over all parameter corners
#   make check     sim + waves + boundary + synth (the full pass)
#   make clean
# ============================================================================
IVERILOG ?= iverilog
VVP      ?= vvp
YOSYS    ?= yosys
PYTHON   ?= python3

RTL := rtl/rate_frontend.v rtl/lane_sampler.v rtl/antiphase_sampler.v
TB  := tb/tb_antiphase_sampler.v
SIM := build/tb.out

# synthesis sweep corners: LANES,DW,CAP
CORNERS := 1,8,4 2,8,4 4,8,4 4,25,4 8,8,4 8,16,4 4,8,2 4,8,3

.PHONY: all sim waves boundary synth sweep check clean

all: sim

sim: $(SIM)
	@mkdir -p build
	cd build && $(VVP) tb.out > sim.log 2>&1
	@cat build/sim.log | grep -E 's[1-7]_|RESULT|PASS|FAIL'

$(SIM): $(TB) $(RTL)
	@mkdir -p build
	$(IVERILOG) -g2012 -o $(SIM) $(TB) $(RTL)

waves: sim
	$(PYTHON) scripts/plot_waveforms.py

boundary: sim
	$(PYTHON) scripts/boundary_report.py

# ---------------------------------------------------------------- synthesis
# check -assert rejects any un-driven signal; the explicit DLATCH select must
# stay empty, otherwise make fails.
synth:
	@for c in "4,8,4"; do \
	  L=$${c%,*}; R=$${c#*,}; D=$${R%,*}; C=$${R#*,}; \
	  echo "--- synth LANES=$$L DW=$$D CAP=$$C"; \
	  $(YOSYS) -q -p 'read_verilog $(RTL); \
	    hierarchy -top antiphase_sampler -chparam LANES $$L -chparam DW $$D -chparam CAP $$C; \
	    proc; opt; check -assert; \
	    select -assert-none t:*DLATCH*' || exit 1; \
	done
	@$(YOSYS) -p 'read_verilog $(RTL); hierarchy -top antiphase_sampler; proc; opt; stat' \
	  | grep -E 'Number of cells|Number of wires' | head -2

sweep:
	@for c in $(CORNERS); do \
	  L=$${c%%,*}; R=$${c#*,}; D=$${R%%,*}; C=$${R#*,}; \
	  echo "--- LANES=$$L DW=$$D CAP=$$C"; \
	  $(YOSYS) -q -p 'read_verilog $(RTL); \
	    hierarchy -top antiphase_sampler -chparam LANES $$L -chparam DW $$D -chparam CAP $$C; \
	    proc; opt; check -assert; \
	    select -assert-none t:*DLATCH*' || exit 1; \
	done

check: sim waves boundary sweep

clean:
	rm -rf build
