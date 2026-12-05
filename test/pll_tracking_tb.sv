// SPDX-License-Identifier: Apache-2.0
`timescale 1ps/1ps
`default_nettype none
module pll_tracking_tb;
    localparam integer START_REF_PS = 269535, END_REF_PS = 256700;
    localparam integer FAULT_REF_PS = 483200;
    localparam integer RAMP_REFS = 1024, PLATEAU_REFS = 2048;
    reg ref_clk = 0, rst_n, enable;
    wire clock, locked, failed;
    pwm_pll pll (.clk_ref(ref_clk), .rst_n(rst_n), .enable(enable),
                 .mult(3'd3), .clk_pll(clock), .locked(locked), .failed(failed));
    integer ref_ps, same_sign, i, lock_refs;
    integer edges = 0, baseline, plateau_baseline, debt, min_debt, max_debt;
    reg [6:0] fake_binary, fake_gray;
    reg fake_phase_good;
    time first_bad, fault_at;
    bit inject_jitter, pending_ref, injected_ref_event, next_ref_event;
    reg [15:0] jitter_lfsr;

    always @(posedge clock) edges = edges + 1;
    always @(posedge failed) fault_at = $time;

    // Re-time the actual synchronizer token by 0 or 1 raw ticks. The
    // stimulus changes timestamps, not the output clock, lock, or phase vote.
    always @(posedge pll.raw_clock) if (inject_jitter) begin
        next_ref_event = pll.raw_ready &&
                         (pending_ref || (pll.ref_event_sample && !jitter_lfsr[0]));
        pending_ref = pll.raw_ready && pll.ref_event_sample && jitter_lfsr[0];
        if (!pll.raw_ready)
            jitter_lfsr = 16'd8691;
        else if (pll.ref_event_sample)
            jitter_lfsr = {jitter_lfsr[14:0], jitter_lfsr[15] ^ jitter_lfsr[13] ^
                                             jitter_lfsr[12] ^ jitter_lfsr[10]};
        #1; injected_ref_event = next_ref_event;
    end

    task check_lock;
        if (locked !== 1'b1 || failed !== 1'b0)
            $fatal(1, "lost lock at reference %0d (period %0d ps)", i, ref_ps);
    endtask

    task check_phase_veto;
        integer pair_no, sample_no;
        begin
            while (pll.reference_cycles[2:0] != 0) @(negedge ref_clk);
            fake_binary = pll.last_count;
            force pll.gray_sync2 = fake_gray;
            force pll.phase_good_sync2 = fake_phase_good;
            // One clean control pair, then three identical count pairs with
            // a single interior phase veto in each 66-edge window.
            for (pair_no = 0; pair_no <= 3; pair_no = pair_no + 1) begin
                for (sample_no = 1; sample_no <= 16; sample_no = sample_no + 1) begin
                    fake_binary = fake_binary + (sample_no == 8 ? 10 : sample_no == 16 ? 6 : 8);
                    fake_gray = fake_binary ^ (fake_binary >> 1);
                    fake_phase_good = !(pair_no != 0 && sample_no == 4);
                    @(posedge ref_clk); #1;
                    // First rejected count: pair 1, sample 8. The 16th
                    // consecutive unqualified reference is pair 2, sample 7.
                    if (pair_no < 2 || (pair_no == 2 && sample_no < 7)) begin
                        check_lock;
                    end else if (locked !== 1'b0 || failed !== 1'b1)
                        $fatal(1, "expected phase-veto fault at pair %0d sample %0d", pair_no, sample_no);
                    @(negedge ref_clk);
                end
            end
            release pll.gray_sync2;
            release pll.phase_good_sync2;
        end
    endtask

    initial begin
        if (!$value$plusargs("SAME_SIGN=%d", same_sign)) same_sign = 0;
        if (same_sign != 0 && same_sign != 2 && same_sign != -2)
            $fatal(1, "expected +SAME_SIGN=0,2,-2");
        inject_jitter = $test$plusargs("QUOTA_JITTER");
        if (inject_jitter && same_sign)
            $fatal(1, "jitter and same-sign fault fixtures are separate");
        if (inject_jitter) force pll.ref_event = injected_ref_event;
        ref_ps = inject_jitter ? 250000 : same_sign ? FAULT_REF_PS : START_REF_PS;
        fork
            forever begin #(ref_ps/2) ref_clk = 1; #(ref_ps-ref_ps/2) ref_clk = 0; end
        join_none
        #1; rst_n = 0; enable = 0;
        repeat (4) @(negedge ref_clk);
        rst_n = 1;
        repeat (4) @(negedge ref_clk);
        #(inject_jitter ? 83333 : same_sign ? 1 : 89845) enable = 1;
        lock_refs = 0;
        while (locked !== 1'b1 && failed !== 1'b1 && lock_refs < (inject_jitter ? 4096 : 128)) begin
            @(posedge ref_clk); #1;
            lock_refs = lock_refs + 1;
        end
        i = 0;
        check_lock;

        @(negedge ref_clk); #1;
        if (inject_jitter) begin
            baseline = edges;
            min_debt = 0;
            max_debt = 0;
            for (i = 1; i <= PLATEAU_REFS; i = i + 1) begin
                @(negedge ref_clk); #1;
                check_lock;
                debt = edges - baseline - 8*i;
                if (debt < min_debt) min_debt = debt;
                if (debt > max_debt) max_debt = debt;
            end
            if (max_debt-min_debt > 8 || debt < -2 || debt > 2)
                $fatal(1, "unbounded phase or rate with bounded capture delay");
            $finish;
        end
        for (i = 1; i <= 256; i = i + 1) begin
            @(negedge ref_clk); #1;
            check_lock;
        end
        if ($test$plusargs("PHASE_VETO")) begin
            check_phase_veto;
        end else if (!same_sign) begin
            // No internal forcing: legal external frequency drifts into the
            // exact 17-raw-tick frame at x8.
            baseline = edges;
            min_debt = 0;
            max_debt = 0;
            for (i = 1; i <= RAMP_REFS + 3 + PLATEAU_REFS; i = i + 1) begin
                if (i <= RAMP_REFS)
                    ref_ps = START_REF_PS + (END_REF_PS-START_REF_PS)*i/RAMP_REFS;
                @(negedge ref_clk); #1;
                check_lock;
                if (i == RAMP_REFS + 3) plateau_baseline = edges;
                debt = edges - baseline - 8*i;
                if (debt < min_debt) min_debt = debt;
                if (debt > max_debt) max_debt = debt;
            end
            debt = edges - plateau_baseline - 8*PLATEAU_REFS;
            if (max_debt-min_debt > 8 || debt < -1 || debt > 1)
                $fatal(1, "unbounded output phase or incorrect plateau rate (%0d:%0d, final %0d)",
                       min_debt, max_debt, debt);
        end else begin
            // After true lock, substitute only the observed Gray count.
            // Opposite-pair support must not excuse persistent rate error.
            @(negedge ref_clk);
            while (!pll.window_update) @(negedge ref_clk);
            first_bad = $time + FAULT_REF_PS/2;
            for (i = 0; i < 2; i = i + 1) begin
                fake_binary = pll.last_count + 64 + same_sign;
                fake_gray = fake_binary ^ (fake_binary >> 1);
                if (i == 0) force pll.gray_sync2 = fake_gray;
                @(posedge ref_clk); #1;
                check_lock;
                if (i == 0) repeat (8) @(negedge ref_clk);
            end
            repeat (8) @(posedge ref_clk); #1;
            if (locked !== 1'b0 || failed !== 1'b1 || fault_at-first_bad != 15*FAULT_REF_PS)
                $fatal(1, "same-sign %0d did not fault on the 16th bad reference", same_sign);
        end
        $finish;
    end
endmodule
`default_nettype wire
