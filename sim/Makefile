# PacketWyrm RTL simulation.
#
# Targets:
#   make sim         build + run the data-plane testbench
#   make wave        rebuild with FST tracing enabled, run, leave
#                    sim_build/data_plane.fst for inspection
#   make clean

VERILATOR ?= verilator
REPO      := $(realpath $(CURDIR)/..)

PHASE3_RTL := \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_pkg.sv \
    $(REPO)/rtl/phase3/pw_parser.sv \
    $(REPO)/rtl/phase3/pw_classifier.sv \
    $(REPO)/rtl/phase3/pw_test_rx_checker.sv \
    $(REPO)/rtl/phase3/pw_flow_gen.sv \
    $(REPO)/rtl/phase3/pw_data_plane.sv

AXIS_RTL := \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_axis_serial.sv

CSR_RTL := \
    $(REPO)/rtl/shared/pw_csr_window.sv \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_window.sv \
    $(REPO)/rtl/phase3/pw_parser.sv \
    $(REPO)/rtl/phase3/pw_classifier.sv \
    $(REPO)/rtl/phase3/pw_test_rx_checker.sv \
    $(REPO)/rtl/phase3/pw_flow_gen.sv \
    $(REPO)/rtl/phase3/pw_data_plane.sv

DPA_RTL := \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_pkg.sv \
    $(REPO)/rtl/shared/pw_csr_window.sv \
    $(REPO)/rtl/phase3/pw_flow_table_bram.sv \
    $(REPO)/rtl/phase3/pw_parser_axis.sv \
    $(REPO)/rtl/phase3/pw_slice_match.sv \
    $(REPO)/rtl/phase3/pw_field_classifier.sv \
    $(REPO)/rtl/phase3/pw_hash_classifier.sv \
    $(REPO)/rtl/phase3/pw_test_rx_checker_bram.sv \
    $(REPO)/rtl/phase3/pw_flowid_map.sv \
    $(REPO)/rtl/phase3/pw_lat_histogram.sv \
    $(REPO)/rtl/phase3/pw_flow_gen_axis.sv \
    $(REPO)/rtl/phase3/pw_flow_gen_multi.sv \
    $(REPO)/rtl/phase3/pw_frame_saf.sv \
    $(REPO)/rtl/phase3/pw_data_plane_axis.sv

FLOW_RTL := \
    $(REPO)/rtl/shared/pw_csr_window.sv \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_window.sv \
    $(REPO)/rtl/phase3/pw_flow_window.sv \
    $(REPO)/rtl/phase3/pw_parser.sv \
    $(REPO)/rtl/phase3/pw_classifier.sv \
    $(REPO)/rtl/phase3/pw_test_rx_checker.sv \
    $(REPO)/rtl/phase3/pw_flow_gen.sv \
    $(REPO)/rtl/phase3/pw_data_plane.sv

STATS_RTL := \
    $(REPO)/rtl/phase3/pw_stats_snapshot.sv

LAT_RTL := \
    $(REPO)/rtl/phase3/pw_lat_histogram.sv

SPI_RTL := \
    $(REPO)/rtl/phase3/pw_spi_flash.sv

FULL_RTL := \
    $(REPO)/rtl/shared/pw_pkg.sv \
    $(REPO)/sim/sim_version_pkg.sv \
    $(REPO)/rtl/shared/pw_csr_window.sv \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_window.sv \
    $(REPO)/rtl/phase3/pw_flow_window.sv \
    $(REPO)/rtl/phase3/pw_flow_table_bram.sv \
    $(REPO)/rtl/phase3/pw_stats_snapshot.sv \
    $(REPO)/rtl/phase3/pw_lat_histogram.sv \
    $(REPO)/rtl/phase3/pw_spi_flash.sv \
    $(REPO)/rtl/phase3/pw_inject_tx_window.sv \
    $(REPO)/rtl/phase3/pw_csr_full.sv

TOP_RTL := \
    $(REPO)/rtl/shared/pw_pkg.sv \
    $(REPO)/sim/sim_version_pkg.sv \
    $(REPO)/rtl/shared/pw_csr_window.sv \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_pkg.sv \
    $(REPO)/rtl/phase3/pw_flow_window.sv \
    $(REPO)/rtl/phase3/pw_flow_table_bram.sv \
    $(REPO)/rtl/phase3/pw_stats_snapshot.sv \
    $(REPO)/rtl/phase3/pw_lat_histogram.sv \
    $(REPO)/rtl/phase3/pw_spi_flash.sv \
    $(REPO)/rtl/phase3/pw_punt_rx_window.sv \
    $(REPO)/rtl/phase3/pw_inject_tx_window.sv \
    $(REPO)/rtl/phase3/pw_csr_full.sv \
    $(REPO)/rtl/phase3/pw_parser_axis.sv \
    $(REPO)/rtl/phase3/pw_slice_match.sv \
    $(REPO)/rtl/phase3/pw_field_classifier.sv \
    $(REPO)/rtl/phase3/pw_hash_classifier.sv \
    $(REPO)/rtl/phase3/pw_test_rx_checker_bram.sv \
    $(REPO)/rtl/phase3/pw_flowid_map.sv \
    $(REPO)/rtl/phase3/pw_flow_gen_axis.sv \
    $(REPO)/rtl/phase3/pw_flow_gen_multi.sv \
    $(REPO)/rtl/phase3/pw_frame_saf.sv \
    $(REPO)/rtl/phase3/pw_data_plane_axis.sv \
    $(REPO)/rtl/phase3/pw_dma_slowpath.sv \
    $(REPO)/rtl/phase3/pw_icap_reboot.sv \
    $(REPO)/rtl/phase3/pw_gpio_sync.sv \
    $(REPO)/rtl/phase3/pwfpga_top_phase3.sv

TB       := data_plane_tb/tb_data_plane.sv
TB_AXIS  := axis_serial_tb/tb_axis_serial.sv
TB_CSR   := csr_window_tb/tb_csr_window.sv
TB_FLOW  := flow_window_tb/tb_flow_window.sv
TB_STATS := stats_snapshot_tb/tb_stats_snapshot.sv
TB_LAT   := lat_histogram_tb/tb_lat_histogram.sv
TB_SPI   := spi_flash_tb/tb_spi_flash.sv
TB_FULL  := csr_full_tb/tb_csr_full.sv
TB_TOP   := phase3_top_tb/tb_phase3_top.sv
TB_VEC   := wire_vectors_tb/tb_wire_vectors.sv
TB_DPA   := data_plane_axis_tb/tb_data_plane_axis.sv
TB_SAF   := frame_saf_tb/tb_frame_saf.sv
TB_PUNT  := punt_window_tb/tb_punt_window.sv
TB_INJ   := inject_window_tb/tb_inject_window.sv
TB_DMA   := dma_slowpath_tb/tb_dma_slowpath.sv
TAXI_AXIS := $(REPO)/rtl/phase2/vendor/taxi/src/axis/rtl
TAXI_SYNC := $(REPO)/rtl/phase2/vendor/taxi/src/sync/rtl
TAXI_LIB  := $(REPO)/rtl/phase2/vendor/taxi/src/lib/rtl
TB_CHK   := test_rx_checker_bram_tb/tb_test_rx_checker_bram.sv
TB_CDC   := mac_cdc_tb/tb_mac_axis_cdc.sv

# Taxi async-FIFO sources for the MAC<->dp_clk CDC unit test.
TAXI_SRC := $(REPO)/rtl/phase2/vendor/taxi/src
CDC_RTL  := $(TAXI_SRC)/axis/rtl/taxi_axis_if.sv \
            $(REPO)/rtl/phase2/pw_mac_axis_cdc.sv
CDC_YDIRS := -y $(TAXI_SRC)/axis/rtl -y $(TAXI_SRC)/lib/rtl -y $(TAXI_SRC)/sync/rtl

# Full Taxi 10G MAC (taxi_eth_mac_10g) for the MAC-inclusive loopback test.
TB_MACLOOP := mac_loopback_tb/tb_mac_loopback.sv
MAC_YDIRS  := -y $(TAXI_SRC)/eth/rtl -y $(TAXI_SRC)/axis/rtl -y $(TAXI_SRC)/lfsr/rtl \
              -y $(TAXI_SRC)/ptp/rtl -y $(TAXI_SRC)/sync/rtl -y $(TAXI_SRC)/stats/rtl \
              -y $(TAXI_SRC)/prim/rtl

CHK_RTL := \
    $(REPO)/rtl/phase3/pw_axis_pkg.sv \
    $(REPO)/rtl/phase3/pw_classifier_pkg.sv \
    $(REPO)/rtl/phase3/pw_test_rx_checker_bram.sv

VECTORS := vectors/bar_image.hex

# Template + patch flow rows in simulation. Testbenches build generator rows
# with the REAL host builder (sw/libpacketwyrm/src/flow_template.c) through a
# small DPI bridge, so there is no SV copy of the header layout to drift.
SW_INC       := $(REPO)/sw/libpacketwyrm/include
FLOW_DPI_OBJ := $(CURDIR)/sim_build/pw_flow_template.o $(CURDIR)/sim_build/pw_flow_dpi.o
FLOW_SIM     := $(REPO)/sim/common/pw_flow_sim_pkg.sv $(REPO)/sim/common/pw_flow_table_model.sv
FLOW_GEN_REF := $(REPO)/sim/ref/pw_flow_gen_multi_ref.sv
TB_EQUIV     := flow_gen_equiv_tb/tb_flow_gen_equiv.sv
EQUIV_ARGS   ?=


VFLAGS := --binary -j 0 \
          -Wall \
          -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
          -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNDRIVEN \
          -Wno-IMPORTSTAR -Wno-WIDTHCONCAT -Wno-BLKSEQ -Wno-GENUNNAMED \
          -Wno-PINCONNECTEMPTY \
          --timing

# (sim_ftb = flow table unit test; sim_equiv = old-vs-new generator equivalence)
.PHONY: sim_ftb sim_equiv sim_pequiv sim_fcequiv sim_sequiv sim_recommit sim_cequiv sim_sched
.PHONY: sim sim_axis sim_csr sim_flow sim_stats sim_lat sim_spi sim_full sim_fga sim_fgm sim_fge sim_pax sim_pbnd sim_saf sim_punt sim_inj sim_dma sim_cdc sim_macloop sim_dpa sim_top sim_vec sim_all wave clean vectors

sim: sim_build/data_plane
	./sim_build/data_plane

sim_axis: sim_build/axis_serial
	./sim_build/axis_serial

sim_csr: sim_build/csr_window
	./sim_build/csr_window

sim_flow: sim_build/flow_window
	./sim_build/flow_window

sim_stats: sim_build/stats_snapshot
	./sim_build/stats_snapshot

sim_lat: sim_build/lat_histogram
	./sim_build/lat_histogram

sim_chk: sim_build/test_rx_checker_bram
	./sim_build/test_rx_checker_bram

sim_slice: sim_build/slice_match
	./sim_build/slice_match

sim_fclass: sim_build/field_classifier
	./sim_build/field_classifier

sim_hclass: sim_build/hash_classifier
	./sim_build/hash_classifier

sim_fidmap: sim_build/flowid_map
	./sim_build/flowid_map

sim_spi: sim_build/spi_flash
	./sim_build/spi_flash

sim_full: sim_build/csr_full
	./sim_build/csr_full

sim_fga: sim_build/flow_gen_axis
	./sim_build/flow_gen_axis

sim_fgm: sim_build/flow_gen_multi
	./sim_build/flow_gen_multi

sim_fge: sim_build/flow_gen_encap
	./sim_build/flow_gen_encap

sim_equiv: sim_build/flow_gen_equiv
	./sim_build/flow_gen_equiv $(EQUIV_ARGS)

sim_ftb: sim_build/flow_table_bram
	./sim_build/flow_table_bram

sim_pbnd: sim_build/parser_bounds
	./sim_build/parser_bounds

sim_pax: sim_build/parser_axis
	./sim_build/parser_axis

sim_saf: sim_build/frame_saf
	./sim_build/frame_saf

sim_punt: sim_build/punt_window
	./sim_build/punt_window

sim_dma: sim_build/dma_slowpath
	./sim_build/dma_slowpath

sim_inj: sim_build/inject_window
	./sim_build/inject_window

sim_cdc: sim_build/mac_axis_cdc
	./sim_build/mac_axis_cdc

sim_build/mac_axis_cdc: $(CDC_RTL) $(TB_CDC)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Wno-TIMESCALEMOD -Wno-MULTIDRIVEN -Wno-INITIALDLY \
	    -Mdir sim_build $(CDC_YDIRS) \
	    --top-module tb_mac_axis_cdc \
	    -o mac_axis_cdc \
	    $(CDC_RTL) $(TB_CDC)

sim_macloop: sim_build/mac_loopback
	./sim_build/mac_loopback

# Vendor Taxi MAC is not lint-clean under our -Wall set -> -Wno-fatal.
sim_build/mac_loopback: $(TB_MACLOOP)
	$(VERILATOR) --binary -j 0 --timing -Wno-fatal \
	    -Mdir sim_build $(MAC_YDIRS) \
	    --top-module tb_mac_loopback \
	    -o mac_loopback \
	    $(TAXI_SRC)/axis/rtl/taxi_axis_if.sv $(TB_MACLOOP)

sim_dpa: sim_build/data_plane_axis
	./sim_build/data_plane_axis

sim_top: sim_build/phase3_top
	./sim_build/phase3_top

# Regenerate the C-side BAR-image vector file the wire-vector TB
# consumes. Depends on the host stack being built; we depend on
# the generator binary by path so re-running this also captures
# any change to csr.h that lands in the host stack.
$(VECTORS): $(REPO)/sw/build/gen_bar_vectors | vectors
	$(REPO)/sw/build/gen_bar_vectors $(VECTORS) vectors/flow_frames.hex

vectors:
	mkdir -p $@

vectors_clean:
	rm -f $(VECTORS)

sim_vec: sim_build/wire_vectors $(VECTORS)
	./sim_build/wire_vectors

sim_all: sim sim_axis sim_csr sim_flow sim_stats sim_lat sim_chk sim_slice sim_fclass sim_hclass sim_fidmap sim_spi sim_icap sim_tsi sim_gsync sim_full sim_fga sim_fgm sim_fge sim_pax sim_pbnd sim_saf sim_punt sim_inj sim_dma sim_cdc sim_macloop sim_dpa sim_top sim_vec sim_ftb sim_equiv sim_pequiv sim_fcequiv sim_sequiv sim_recommit sim_cequiv sim_sched

wave: VFLAGS += --trace-fst
wave: clean sim_build/data_plane
	./sim_build/data_plane
	@echo "trace: sim_build/data_plane.fst"

sim_build/data_plane: $(PHASE3_RTL) $(TB)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_data_plane \
	    -o data_plane \
	    $(PHASE3_RTL) $(TB)

sim_build/axis_serial: $(AXIS_RTL) $(TB_AXIS)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_axis_serial \
	    -o axis_serial \
	    $(AXIS_RTL) $(TB_AXIS)

sim_build/csr_window: $(CSR_RTL) $(TB_CSR)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_csr_window \
	    -o csr_window \
	    $(CSR_RTL) $(TB_CSR)

sim_build/flow_window: $(FLOW_RTL) $(TB_FLOW)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_flow_window \
	    -o flow_window \
	    $(FLOW_RTL) $(TB_FLOW)

sim_build/stats_snapshot: $(STATS_RTL) $(TB_STATS)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_stats_snapshot \
	    -o stats_snapshot \
	    $(STATS_RTL) $(TB_STATS)

sim_build/lat_histogram: $(LAT_RTL) $(TB_LAT)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_lat_histogram \
	    -o lat_histogram \
	    $(LAT_RTL) $(TB_LAT)

sim_build/test_rx_checker_bram: $(CHK_RTL) $(TB_CHK)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_test_rx_checker_bram \
	    -o test_rx_checker_bram \
	    $(CHK_RTL) $(TB_CHK)

sim_build/slice_match: $(REPO)/rtl/phase3/pw_slice_match.sv slice_match_tb/tb_slice_match.sv
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_slice_match \
	    -o slice_match \
	    $(REPO)/rtl/phase3/pw_slice_match.sv slice_match_tb/tb_slice_match.sv

sim_build/field_classifier: $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_slice_match.sv $(REPO)/rtl/phase3/pw_field_classifier.sv field_classifier_tb/tb_field_classifier.sv
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_field_classifier \
	    -o field_classifier \
	    $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_slice_match.sv $(REPO)/rtl/phase3/pw_field_classifier.sv field_classifier_tb/tb_field_classifier.sv

sim_build/hash_classifier: $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_hash_classifier.sv hash_classifier_tb/tb_hash_classifier.sv
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_hash_classifier \
	    -o hash_classifier \
	    $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_hash_classifier.sv hash_classifier_tb/tb_hash_classifier.sv

sim_build/flowid_map: $(REPO)/rtl/phase3/pw_flowid_map.sv flowid_map_tb/tb_flowid_map.sv
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_flowid_map \
	    -o flowid_map \
	    $(REPO)/rtl/phase3/pw_flowid_map.sv flowid_map_tb/tb_flowid_map.sv



sim_build/spi_flash: $(SPI_RTL) $(TB_SPI)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET \
	    -Mdir sim_build \
	    --top-module tb_spi_flash \
	    -o spi_flash \
	    $(SPI_RTL) $(TB_SPI)

sim_build/csr_full: $(FULL_RTL) $(TB_FULL)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_csr_full \
	    -o csr_full \
	    $(FULL_RTL) $(TB_FULL)

sim_build/parser_axis: $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_flow_gen_axis.sv $(REPO)/rtl/phase3/pw_parser_axis.sv parser_axis_tb/tb_parser_axis.sv
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_parser_axis -o parser_axis $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_flow_gen_axis.sv $(REPO)/rtl/phase3/pw_parser_axis.sv parser_axis_tb/tb_parser_axis.sv

sim_build/parser_bounds: $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_parser_axis.sv parser_bounds_tb/tb_parser_bounds.sv
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_parser_bounds -o parser_bounds $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_parser_axis.sv parser_bounds_tb/tb_parser_bounds.sv

sim_build/flow_gen_axis: $(REPO)/rtl/phase3/pw_flow_gen_axis.sv flow_gen_axis_tb/tb_flow_gen_axis.sv
	$(VERILATOR) $(VFLAGS) -Mdir sim_build --top-module tb_flow_gen_axis -o flow_gen_axis $(REPO)/rtl/phase3/pw_flow_gen_axis.sv flow_gen_axis_tb/tb_flow_gen_axis.sv

sim_build/flow_gen_multi: $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(REPO)/rtl/phase3/pw_parser_axis.sv flow_gen_multi_tb/tb_flow_gen_multi.sv $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_flow_gen_multi -o flow_gen_multi $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(REPO)/rtl/phase3/pw_parser_axis.sv flow_gen_multi_tb/tb_flow_gen_multi.sv $(FLOW_DPI_OBJ)

sim_build/flow_gen_encap: $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(REPO)/rtl/phase3/pw_parser_axis.sv flow_gen_encap_tb/tb_flow_gen_encap.sv $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_flow_gen_encap -o flow_gen_encap $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(REPO)/rtl/phase3/pw_parser_axis.sv flow_gen_encap_tb/tb_flow_gen_encap.sv $(FLOW_DPI_OBJ)

sim_build/flow_table_bram: $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(REPO)/rtl/phase3/pw_flow_table_bram.sv flow_table_bram_tb/tb_flow_table_bram.sv $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_flow_table_bram -o flow_table_bram $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(REPO)/rtl/phase3/pw_flow_table_bram.sv flow_table_bram_tb/tb_flow_table_bram.sv $(FLOW_DPI_OBJ)

$(CURDIR)/sim_build/pw_flow_template.o: $(REPO)/sw/libpacketwyrm/src/flow_template.c $(wildcard $(SW_INC)/packetwyrm/*.h)
	mkdir -p sim_build
	$(CC) -std=c11 -O2 -fPIC -Wall -I$(SW_INC) -c -o $@ $<

$(CURDIR)/sim_build/pw_flow_dpi.o: $(REPO)/sim/common/pw_flow_dpi.c $(wildcard $(SW_INC)/packetwyrm/*.h)
	mkdir -p sim_build
	$(CC) -std=c11 -O2 -fPIC -Wall -I$(SW_INC) -c -o $@ $<

# Reference parser (sim/ref, frozen) vs production parser, cycle by cycle.
PARSER_EQUIV_SRC = $(REPO)/rtl/phase3/pw_classifier_pkg.sv ref/pw_parser_axis_ref.sv $(REPO)/rtl/phase3/pw_parser_axis.sv parser_equiv_tb/tb_parser_equiv.sv
sim_build/parser_equiv: $(PARSER_EQUIV_SRC)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_parser_equiv -o parser_equiv $(PARSER_EQUIV_SRC)
sim_pequiv: sim_build/parser_equiv
	./sim_build/parser_equiv $(PEQUIV_ARGS)

# Reference field classifier (sim/ref, frozen) vs production, cycle by cycle.
FCLASS_EQUIV_SRC = $(REPO)/rtl/phase3/pw_classifier_pkg.sv $(REPO)/rtl/phase3/pw_slice_match.sv ref/pw_field_classifier_ref.sv $(REPO)/rtl/phase3/pw_field_classifier.sv fclass_equiv_tb/tb_fclass_equiv.sv
sim_build/fclass_equiv: $(FCLASS_EQUIV_SRC)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_fclass_equiv -o fclass_equiv $(FCLASS_EQUIV_SRC)
sim_fcequiv: sim_build/fclass_equiv
	./sim_build/fclass_equiv $(FCEQUIV_ARGS)

# Reference stats snapshot (sim/ref, frozen) vs production, cycle by cycle.
STATS_EQUIV_SRC = ref/pw_stats_snapshot_ref.sv $(REPO)/rtl/phase3/pw_stats_snapshot.sv stats_equiv_tb/tb_stats_equiv.sv
sim_build/stats_equiv: $(STATS_EQUIV_SRC)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_stats_equiv -o stats_equiv $(STATS_EQUIV_SRC)
sim_sequiv: sim_build/stats_equiv
	./sim_build/stats_equiv $(SEQUIV_ARGS)

# Re-commit a transmitting flow's row: every frame must be wholly old or new.
RECOMMIT_SRC = $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(REPO)/rtl/phase3/pw_flow_table_bram.sv $(REPO)/rtl/phase3/pw_flow_gen_multi.sv flow_recommit_tb/tb_flow_recommit.sv
sim_build/flow_recommit: $(RECOMMIT_SRC) $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_flow_recommit -o flow_recommit $(RECOMMIT_SRC) $(FLOW_DPI_OBJ)
sim_recommit: sim_build/flow_recommit
	./sim_build/flow_recommit $(RECOMMIT_ARGS)

# Reference RX checker (sim/ref, frozen) vs production, cycle by cycle.
CHK_EQUIV_SRC = $(REPO)/rtl/phase3/pw_axis_pkg.sv $(REPO)/rtl/phase3/pw_classifier_pkg.sv ref/pw_test_rx_checker_bram_ref.sv $(REPO)/rtl/phase3/pw_test_rx_checker_bram.sv chk_equiv_tb/tb_chk_equiv.sv
sim_build/chk_equiv: $(CHK_EQUIV_SRC)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_chk_equiv -o chk_equiv $(CHK_EQUIV_SRC)
sim_cequiv: sim_build/chk_equiv
	./sim_build/chk_equiv $(CEQUIV_ARGS)

# RAM-based scheduler vs the frozen flip-flop scheduler: pacing, rates, bursts.
FLOW_SCHED_SRC := $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) \
    $(REPO)/sim/ref/pw_flow_gen_multi_sref.sv $(REPO)/rtl/phase3/pw_flow_gen_multi.sv \
    flow_sched_tb/tb_flow_sched.sv
sim_build/flow_sched: $(FLOW_SCHED_SRC) $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Wno-BLKANDNBLK -Wno-MULTIDRIVEN \
	    -Mdir sim_build --top-module tb_flow_sched -o flow_sched $(FLOW_SCHED_SRC) $(FLOW_DPI_OBJ)
sim_sched: sim_build/flow_sched
	./sim_build/flow_sched

# Old generator (sim/ref, frozen) vs new generator: the same frames per flow.
sim_build/flow_gen_equiv: $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(FLOW_GEN_REF) $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(TB_EQUIV) $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Wno-BLKANDNBLK -Wno-MULTIDRIVEN \
	    -Mdir sim_build --top-module tb_flow_gen_equiv -o flow_gen_equiv \
	    $(REPO)/rtl/phase3/pw_axis_pkg.sv $(FLOW_SIM) $(FLOW_GEN_REF) \
	    $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(TB_EQUIV) $(FLOW_DPI_OBJ)


sim_build/frame_saf: $(REPO)/rtl/phase3/pw_frame_saf.sv $(TB_SAF)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET \
	    -Mdir sim_build \
	    --top-module tb_frame_saf \
	    -o frame_saf \
	    $(REPO)/rtl/phase3/pw_frame_saf.sv $(TB_SAF)

sim_build/punt_window: $(REPO)/rtl/phase3/pw_punt_rx_window.sv $(TB_PUNT)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET \
	    -Mdir sim_build \
	    --top-module tb_punt_window \
	    -o punt_window \
	    $(REPO)/rtl/phase3/pw_punt_rx_window.sv $(TB_PUNT)

sim_build/inject_window: $(REPO)/rtl/phase3/pw_inject_tx_window.sv $(TB_INJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET \
	    -Mdir sim_build \
	    --top-module tb_inject_window \
	    -o inject_window \
	    $(REPO)/rtl/phase3/pw_inject_tx_window.sv $(TB_INJ)

# DMA slow-path bridge. Uses the taxi async-FIFO+adapter (resolved from the taxi
# rtl dirs via -y). SYNCASYNCNET/MULTIDRIVEN are expected for the CDC FIFO.
sim_build/dma_slowpath: $(REPO)/rtl/phase3/pw_dma_slowpath.sv $(TB_DMA)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD \
	    -Wno-PINMISSING -Wno-UNOPTFLAT \
	    -y $(TAXI_AXIS) -y $(TAXI_SYNC) -y $(TAXI_LIB) \
	    -Mdir sim_build \
	    --top-module tb_dma_slowpath \
	    -o dma_slowpath \
	    $(REPO)/rtl/phase3/pw_dma_slowpath.sv $(TB_DMA)

sim_build/data_plane_axis: $(DPA_RTL) $(FLOW_SIM) $(TB_DPA) $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET \
	    -Mdir sim_build \
	    --top-module tb_data_plane_axis \
	    -o data_plane_axis \
	    $(DPA_RTL) $(FLOW_SIM) $(TB_DPA) $(FLOW_DPI_OBJ)

# The core now instantiates pw_dma_slowpath (taxi async-FIFO+adapter), resolved
# from the taxi rtl dirs via -y. SYNCASYNCNET/MULTIDRIVEN/UNOPTFLAT are expected
# for the CDC FIFO (same as the standalone sim_dma rule).
sim_build/phase3_top: $(TOP_RTL) $(FLOW_SIM) $(TB_TOP) $(FLOW_DPI_OBJ)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN -Wno-UNOPTFLAT \
	    -Wno-PINMISSING -Wno-TIMESCALEMOD \
	    -y $(TAXI_AXIS) -y $(TAXI_SYNC) -y $(TAXI_LIB) \
	    -Mdir sim_build \
	    --top-module tb_phase3_top \
	    -o phase3_top \
	    $(TOP_RTL) $(FLOW_SIM) $(TB_TOP) $(FLOW_DPI_OBJ)

sim_build/wire_vectors: $(FULL_RTL) $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(TB_VEC)
	$(VERILATOR) $(VFLAGS) \
	    -Mdir sim_build \
	    --top-module tb_wire_vectors \
	    -o wire_vectors \
	    $(FULL_RTL) $(REPO)/rtl/phase3/pw_flow_gen_multi.sv $(TB_VEC)

# Tell the C generator to live under sw/. Always re-run the sub-make so a change
# to csr.h / flow_template.c rebuilds it (and thereby regenerates the vectors).
.PHONY: FORCE
FORCE:
$(REPO)/sw/build/gen_bar_vectors: FORCE
	$(MAKE) -C $(REPO)/sw gen_bar_vectors

clean:
	rm -rf sim_build

ICAP_RTL := $(REPO)/rtl/phase3/pw_icap_reboot.sv
TB_ICAP  := icap_reboot_tb/tb_icap_reboot.sv
sim_icap: sim_build/icap_reboot
	./sim_build/icap_reboot
sim_build/icap_reboot: $(ICAP_RTL) $(TB_ICAP)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_icap_reboot -o icap_reboot $(ICAP_RTL) $(TB_ICAP)

TSI_RTL := $(REPO)/rtl/phase3/pw_ts_gray_cdc.sv $(REPO)/rtl/phase3/pw_ts_insert.sv
TB_TSI  := ts_insert_tb/tb_ts_insert.sv
sim_tsi: sim_build/ts_insert
	./sim_build/ts_insert
sim_build/ts_insert: $(TSI_RTL) $(TB_TSI)
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_ts_insert -o ts_insert $(REPO)/rtl/phase3/pw_ts_insert.sv $(TB_TSI)

sim_gsync: sim_build/gpio_sync
	./sim_build/gpio_sync
sim_build/gpio_sync: $(REPO)/rtl/phase3/pw_gpio_sync.sv gpio_sync_tb/tb_gpio_sync.sv
	$(VERILATOR) $(VFLAGS) -Wno-SYNCASYNCNET -Mdir sim_build --top-module tb_gpio_sync -o gpio_sync $(REPO)/rtl/phase3/pw_gpio_sync.sv gpio_sync_tb/tb_gpio_sync.sv
