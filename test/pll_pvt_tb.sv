// SPDX-License-Identifier: Apache-2.0
// Standalone closed-loop measurement. The oscillator model and its corner are
// selected at compile/run time; this bench never forces a tap or the lock bit.
`timescale 1ps/1ps
`default_nettype none
module pll_pvt_tb;
    reg ref_clk = 0, rst_n, enable;
    reg [2:0] multiplier;
    wire clock, locked, failed;
    pwm_pll pll (.clk_ref(ref_clk), .rst_n(rst_n), .enable(enable),
                 .mult(multiplier), .clk_pll(clock), .locked(locked), .failed(failed));
    integer ref_ps, exponent, start_ps, track_cycles;
    integer elapsed, rise_count = 0, start_count, expected, err, err_min, err_max;
    integer lock_cycles;
    integer fault_ref_ps, saved_ref_ps, fault_cycles;
    bit measure = 0, lock_lost = 0;
    time last_rise, last_fall, low_min, low_max, high_min, high_max, period_min, period_max;
    always @(negedge locked) if (measure) lock_lost = 1;
    always @(posedge clock) if (measure) begin
        rise_count = rise_count + 1;
        if (last_rise != 0) begin
            if ($time-last_rise < period_min) period_min = $time-last_rise;
            if ($time-last_rise > period_max) period_max = $time-last_rise;
        end
        if (last_fall != 0) begin
            if ($time-last_fall < low_min) low_min = $time-last_fall;
            if ($time-last_fall > low_max) low_max = $time-last_fall;
        end
        last_rise = $time;
    end
    always @(negedge clock) if (measure) begin
        if (last_rise != 0) begin
            if ($time-last_rise < high_min) high_min = $time-last_rise;
            if ($time-last_rise > high_max) high_max = $time-last_rise;
        end
        last_fall = $time;
    end
    initial begin
        if (!$value$plusargs("REF_PS=%d", ref_ps) || ref_ps < 250000 || ref_ps > 1000000 ||
            !$value$plusargs("MULT_EXP=%d", exponent) || exponent < 1 || exponent > 3)
            $fatal(1, "expected +REF_PS=250000..1000000 and +MULT_EXP=1..3");
        if (!$value$plusargs("START_PS=%d", start_ps)) start_ps = 1;
        if (!$value$plusargs("TRACK_CYCLES=%d", track_cycles)) track_cycles = 4096;
        if (!$value$plusargs("FAULT_REF_PS=%d", fault_ref_ps)) fault_ref_ps = 0;
        if (fault_ref_ps != 0 && fault_ref_ps < 8_000_000)
            $fatal(1, "FAULT_REF_PS must exceed the reciprocal frame range (>=8000000 ps)");
        if (start_ps < 0 || start_ps >= ref_ps || track_cycles < 32) $fatal(1, "invalid observation interval");
        multiplier = exponent;
        fork
            forever begin #(ref_ps/2) ref_clk = 1; #(ref_ps-ref_ps/2) ref_clk = 0; end
        join_none
        // Assert reset after elaboration: asynchronous oscillator-domain flops
        // must see a reset edge even though their clock is stopped.
        #1; rst_n = 0; enable = 0;
        repeat (4) @(negedge ref_clk);
        rst_n = 1;
        repeat (4) @(negedge ref_clk);
        #(start_ps) enable = 1;
        lock_cycles = 0;
        while (locked !== 1'b1 && failed !== 1'b1 && lock_cycles < 4096) begin
            @(posedge ref_clk); #1; lock_cycles = lock_cycles + 1;
        end
        if (locked !== 1'b1 || failed !== 1'b0) $fatal(1, "acquisition failed at %0d ref cycles", lock_cycles);
        low_min = '1; high_min = '1; period_min = '1;
        low_max = 0; high_max = 0; period_max = 0; last_rise = 0; last_fall = 0;
        measure = 1;
        // Sample at the same phase each time. Whole-cycle edge count measures
        // frequency independently of the DUT's internal lock discriminator.
        @(negedge ref_clk); #1; start_count = rise_count; err_min = 0; err_max = 0;
        for (elapsed = 1; elapsed <= track_cycles; elapsed = elapsed + 1) begin
            @(negedge ref_clk); #1;
            if (lock_lost || locked !== 1'b1 || failed !== 1'b0) $fatal(1, "lost lock at %0d ref cycles", elapsed);
            expected = elapsed << exponent;
            err = rise_count-start_count-expected;
            if (err < err_min) err_min = err;
            if (err > err_max) err_max = err;
        end
        $display("PLL_MEASURE ref_ps=%0d exp=%0d lock_cycles=%0d track_cycles=%0d edge_err=%0d err_min=%0d err_max=%0d period_ps=%0d:%0d high_ps=%0d:%0d low_ps=%0d:%0d", ref_ps, exponent, lock_cycles, track_cycles, err, err_min, err_max, period_min, period_max, high_min, high_max, low_min, low_max);
        // PWM quality screen, not a jitter prediction: reject half pulses
        // outside [1/4, 3/4] of nominal or full periods outside [1/2, 3/2].
        // Cross-multiply in ps to avoid rounding small pulses into tolerance.
        if (4*(low_min << exponent) < ref_ps || 4*(high_min << exponent) < ref_ps ||
            4*(low_max << exponent) > 3*ref_ps || 4*(high_max << exponent) > 3*ref_ps ||
            2*(period_min << exponent) < ref_ps || 2*(period_max << exponent) > 3*ref_ps)
            $fatal(1, "out-of-band pulse while locked");
        if (err_max-err_min > (1 << exponent)) $fatal(1, "unbounded phase excursion");
        if (fault_ref_ps != 0) begin
            // This is a fault injection, not a promise that an in-range
            // reference can be reprogrammed during active PWM operation.
            measure = 0;
            saved_ref_ps = ref_ps;
            ref_ps = fault_ref_ps;
            fault_cycles = 0;
            while (failed !== 1'b1 && fault_cycles < 128) begin
                @(posedge ref_clk); #1; fault_cycles = fault_cycles + 1;
            end
            if (locked !== 1'b0 || failed !== 1'b1)
                $fatal(1, "out-of-range reference step did not fault");
            enable = 0;
            @(negedge ref_clk);
            #1; ref_ps = saved_ref_ps;
            repeat (8) @(negedge ref_clk);
            #(start_ps) enable = 1;
            lock_cycles = 0;
            while (locked !== 1'b1 && failed !== 1'b1 && lock_cycles < 4096) begin
                @(posedge ref_clk); #1; lock_cycles = lock_cycles + 1;
            end
            if (locked !== 1'b1 || failed !== 1'b0)
                $fatal(1, "reacquisition failed after out-of-range reference step");
            $display("PLL_FAULT_STEP fault_ref_ps=%0d fault_cycles=%0d reacquire_cycles=%0d",
                     fault_ref_ps, fault_cycles, lock_cycles);
        end
        $finish;
    end
endmodule
`default_nettype wire
