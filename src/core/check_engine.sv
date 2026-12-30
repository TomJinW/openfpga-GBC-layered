// Cartridge / ROM file checker. One clock domain (clk_74a, 74.25 MHz).
//
// ROM file:  the file is checksummed as APF streams it in; nothing is stored.
// Cartridge: ROM CHECK reads the whole ROM twice. SRAM TEST copies the save
//            memory into block RAM, writes two patterns, then writes the copy
//            back and verifies it.
module check_engine #(
  parameter SETTLE_CYCLES = 24'd14_850_000,  // 200 ms after cartridge power
  parameter T_CS_ON  = 8,     // bus cycle, in clk cycles
  parameter T_WD_ON  = 16,
  parameter T_STB_ON = 20,
  parameter T_STB_OFF = 90,   // /RD and /WR low for ~940 ns
  parameter T_WD_OFF = 108,
  parameter T_CS_OFF = 116,
  parameter T_END    = 124    // ~1.7 us per access
) (
  input  wire         clk,

  input  wire         start,        // level: the host has released reset
  input  wire         cart_mode,    // "Play Cartridge" was chosen

  // ROM file stream
  input  wire         file_begin,   // pulse: the ROM slot is about to be written
  input  wire [31:0]  file_size,
  input  wire         file_wr,      // one 32-bit word, first byte in [31:24]
  input  wire [23:0]  file_addr,
  input  wire [31:0]  file_data,

  input  wire [15:0]  keys,

  // cartridge bus
  output reg  [15:0]  bus_addr = 0,
  output reg  [7:0]   bus_wdata = 0,
  output reg          bus_drive = 0,
  output reg          bus_cs_n = 1,
  output reg          bus_rd_n = 1,
  output reg          bus_wr_n = 1,
  input  wire [7:0]   bus_rdata,

  // state for the screen
  output reg  [3:0]   screen = 0,
  output reg          cursor = 0,           // 0 = ROM CHECK, 1 = SRAM TEST
  output reg  [255:0] header = 0,           // 0130..014F, 0130 in bits 7:0
  output reg          header_ok = 0,        // logo and header checksum
  output reg          hchk_ok = 0,
  output reg  [15:0]  sum = 0,              // global checksum of the data read
  output reg  [31:0]  crc_out = 0,
  output reg          reads_same = 0,
  output reg          size_ok = 0,
  output wire         rom_supported,
  output wire         sram_supported,
  output wire         has_ram,
  output reg          pass_no = 0,
  output wire [3:0]   progress,             // 0..15 of the current step
  output reg  [2:0]   sram_step = 0,
  output reg          sram_unstable = 0,
  output reg  [23:0]  bad_bcd = 0,          // bad bytes, six decimal digits
  output reg  [16:0]  first_bad = 0,
  output reg  [7:0]   bad_bits = 0,
  output reg          restore_bad = 0
);
  localparam SC_WAIT = 0, SC_NOCART = 1, SC_MENU = 2, SC_CONFIRM = 3,
             SC_ROMRUN = 4, SC_ROMRES = 5, SC_RAMRUN = 6, SC_RAMRES = 7,
             SC_NOFILE = 8;

  // ---------------------------------------------------------------- header
  wire [7:0] h_type = header[8*23 +: 8];    // 0147
  wire [7:0] h_rom  = header[8*24 +: 8];    // 0148
  wire [7:0] h_ram  = header[8*25 +: 8];    // 0149
  wire [15:0] h_sum = {header[8*30 +: 8], header[8*31 +: 8]};

  wire m_none = h_type == 8'h00 || h_type == 8'h08 || h_type == 8'h09;
  wire m_mbc1 = h_type >= 8'h01 && h_type <= 8'h03;
  wire m_mbc2 = h_type == 8'h05 || h_type == 8'h06;
  wire m_mbc3 = h_type >= 8'h0F && h_type <= 8'h13;
  wire m_mbc5 = h_type >= 8'h19 && h_type <= 8'h1E;
  wire m_rumble = h_type >= 8'h1C && h_type <= 8'h1E;
  wire mapper_ok = m_none || m_mbc1 || m_mbc2 || m_mbc3 || m_mbc5;

  assign rom_supported = mapper_ok && h_rom <= 8'd8;
  assign has_ram = m_mbc2 || h_ram != 0;
  // A rumble cartridge uses bank bit 3 for the motor, so 128 KiB cannot exist.
  assign sram_supported = mapper_ok && has_ram &&
                          (m_mbc2 || (h_ram <= 8'd5 && !(m_rumble && h_ram == 8'd4)));

  reg [16:0] ram_last;    // last byte index of the save memory
  always @* begin
    if (m_mbc2) ram_last = 17'd511;
    else case (h_ram)
      8'd1: ram_last = 17'd2047;
      8'd2: ram_last = 17'd8191;
      8'd3: ram_last = 17'd32767;
      8'd4: ram_last = 17'd131071;
      8'd5: ram_last = 17'd65535;
      default: ram_last = 17'd8191;
    endcase
  end

  wire [9:0] rom_banks = 10'd2 << h_rom[3:0];

  // --------------------------------------------------------- byte summing
  // Shared by the file stream and the cartridge reader.
  function automatic [31:0] crc_next(input [31:0] c, input [7:0] d);
    integer i;
    reg [31:0] x;
    begin
      x = c ^ {24'd0, d};
      for (i = 0; i < 8; i = i + 1) x = x[0] ? (x >> 1) ^ 32'hEDB88320 : x >> 1;
      crc_next = x;
    end
  endfunction

  localparam [383:0] LOGO = 384'hCEED6666CC0D000B03730083000C000D0008111F8889000EDCCC6EE6DDDDD999BBBB67636E0EECCCDDDC999FBBB9333E;

  reg        feed = 0;
  reg [23:0] feed_off = 0;
  reg [7:0]  feed_data = 0;
  reg        acc_clear = 0;
  reg [31:0] crc = 32'hFFFFFFFF;
  reg [7:0]  hchk = 0;
  reg        logo_ok = 1;
  wire [23:0] logo_index = feed_off - 24'h104;
  wire [23:0] head_index = feed_off - 24'h130;

  always @(posedge clk) begin
    if (acc_clear) begin
      crc <= 32'hFFFFFFFF;
      sum <= 0;
      hchk <= 0;
      logo_ok <= 1;
    end else if (feed) begin
      crc <= crc_next(crc, feed_data);
      if (feed_off != 24'h14E && feed_off != 24'h14F) sum <= sum + feed_data;
      if (feed_off >= 24'h104 && feed_off < 24'h134)
        logo_ok <= logo_ok && feed_data == LOGO[(6'd47 - logo_index[5:0])*8 +: 8];
      if (feed_off >= 24'h134 && feed_off <= 24'h14C) hchk <= hchk - feed_data - 8'd1;
    end
    if (feed && feed_off >= 24'h130 && feed_off < 24'h150)
      header[head_index[4:0]*8 +: 8] <= feed_data;
  end

  // ------------------------------------------------------------ block RAM
  reg [7:0] save_copy [0:131071];
  reg        copy_we = 0;
  reg [16:0] copy_addr = 0;
  reg [7:0]  copy_wd = 0;
  reg [7:0]  copy_q = 0;
  always @(posedge clk) begin
    if (copy_we) save_copy[copy_addr] <= copy_wd;
    copy_q <= save_copy[copy_addr];
  end

  // ------------------------------------------------------------ bus cycle
  reg       op_go = 0, op_write = 0, op_ram = 0;
  reg       op_busy = 0, op_done = 0;
  reg [7:0] op_count = 0;
  reg [7:0] rd_sync = 0, rd_value = 0;

  always @(posedge clk) begin
    rd_sync <= bus_rdata;
    op_done <= 0;
    if (op_go) begin
      op_busy <= 1;
      op_count <= 0;
    end else if (op_busy) begin
      op_count <= op_count + 1'b1;
      if (op_count == T_CS_ON && op_ram) bus_cs_n <= 0;
      if (op_count == T_WD_ON && op_write) bus_drive <= 1;
      if (op_count == T_STB_ON) begin
        if (op_write) bus_wr_n <= 0; else bus_rd_n <= 0;
      end
      if (op_count == T_STB_OFF) begin
        if (!op_write) rd_value <= rd_sync;
        bus_wr_n <= 1;
        bus_rd_n <= 1;
      end
      if (op_count == T_WD_OFF) bus_drive <= 0;
      if (op_count == T_CS_OFF) bus_cs_n <= 1;
      if (op_count == T_END) begin
        op_busy <= 0;
        op_done <= 1;
      end
    end
  end

  // ------------------------------------------------------------ sequencer
  localparam
    S_BOOT = 0, S_SETTLE = 1, S_HDR = 2, S_HDR_GOT = 3, S_HDR_END = 4, S_RUMBLE = 5,
    S_UI = 6, S_FILE = 7,
    S_ROM_BEGIN = 8, S_ROM_BANK = 9, S_ROM_M1 = 10, S_ROM_M2 = 11, S_ROM_M3 = 12,
    S_ROM_READ = 13, S_ROM_GOT = 14, S_ROM_PASS = 15,
    S_RAM_EN = 16, S_RAM_MODE = 17, S_RAM_STEP = 18, S_RAM_BANK = 19, S_RAM_FETCH = 20,
    S_RAM_FETCH2 = 21, S_RAM_OP = 22, S_RAM_CHECK = 23, S_RAM_NEXT = 24,
    S_RAM_END1 = 25, S_RAM_END2 = 26, S_RAM_END3 = 27, S_RAM_DONE = 28,
    S_WAIT = 29;

  reg [4:0]  state = S_BOOT, ret = S_BOOT;
  reg [23:0] timer = 0;
  reg [6:0]  hi = 0;
  reg [8:0]  bank = 0;
  reg [13:0] off = 0;
  reg [16:0] idx = 0;
  reg [15:0] sum_first = 0;
  reg [31:0] crc_first = 0;
  reg [15:0] keys_prev = 16'hFFFF;
  wire [15:0] pressed = keys & ~keys_prev;
  reg cancel = 0;           // B seen while a bus access was running

  // MBC1 reaches banks 20/40/60h only through the low window in mode 1.
  wire mbc1_low = m_mbc1 && bank[4:0] == 0 && bank != 0;
  wire low_window = bank == 0 || mbc1_low;

  // Issue one bus access, then continue in state `back`.
  task bus(input write, input ram, input [15:0] a, input [7:0] d, input [4:0] back);
    begin
      bus_addr <= a;
      bus_wdata <= d;
      op_write <= write;
      op_ram <= ram;
      op_go <= 1;
      ret <= back;
      state <= S_WAIT;
    end
  endtask

  // Test pattern: every address line changes the value.
  wire [7:0] pattern = idx[7:0] ^ {idx[12:8], idx[15:13]} ^ {8{idx[16]}} ^ 8'h5A;
  wire [7:0] ram_mask = m_mbc2 ? 8'h0F : 8'hFF;
  // Steps: 0 copy, 1 re-read, 2 write P, 3 check P, 4 write ~P, 5 check ~P,
  //        6 write copy back, 7 check copy
  wire step_writes = sram_step == 2 || sram_step == 4 || sram_step == 6;
  wire [7:0] step_value = sram_step == 2 || sram_step == 3 ? pattern :
                          sram_step == 4 || sram_step == 5 ? ~pattern : copy_q;
  wire [7:0] diff = (rd_value ^ step_value) & ram_mask;

  function automatic [23:0] bcd_inc(input [23:0] v);
    integer i;
    reg carry;
    begin
      bcd_inc = v;
      carry = v != 24'h999999;
      for (i = 0; i < 6; i = i + 1)
        if (carry) begin
          if (bcd_inc[i*4 +: 4] == 9) bcd_inc[i*4 +: 4] = 0;
          else begin
            bcd_inc[i*4 +: 4] = bcd_inc[i*4 +: 4] + 1'b1;
            carry = 0;
          end
        end
    end
  endfunction

  // Progress of the running step as 0..15.
  wire [9:0] bank_wide = {1'b0, bank};
  wire [13:0] rom_pos = {pass_no, 13'd0} | ({4'd0, bank_wide} << (4'd12 - h_rom[3:0]));
  wire [3:0] ram_pos = m_mbc2 ? idx[8:5] :
                       h_ram == 1 ? idx[10:7] : h_ram == 2 ? idx[12:9] :
                       h_ram == 3 ? idx[14:11] : h_ram == 4 ? idx[16:13] : idx[15:12];
  assign progress = screen == SC_ROMRUN ? rom_pos[13:10] : ram_pos;

  // ---- ROM file: split each word into bytes for the summing logic above.
  reg [31:0] word = 0;
  reg [23:0] word_addr = 0;
  reg [2:0]  word_left = 0;
  reg [31:0] file_count = 0;

  always @(posedge clk) begin
    keys_prev <= keys;
    op_go <= 0;
    feed <= 0;
    acc_clear <= 0;
    copy_we <= 0;
    if (pressed[5]) cancel <= 1;

    if (file_begin) begin
      acc_clear <= 1;
      file_count <= 0;
      word_left <= 0;
    end

    if (file_wr) begin
      word <= file_data;
      word_addr <= file_addr;
      word_left <= 4;
    end else if (word_left != 0) begin
      if ({8'd0, word_addr} < file_size) begin
        feed <= 1;
        feed_off <= word_addr;
        feed_data <= word[31:24];
        file_count <= file_count + 1'b1;
      end
      word <= word << 8;
      word_addr <= word_addr + 1'b1;
      word_left <= word_left - 1'b1;
    end

    case (state)
      S_BOOT: if (start) begin
        if (cart_mode) begin
          timer <= 0;
          state <= S_SETTLE;
        end else state <= S_FILE;
      end

      // ROM file: everything was summed while it was loading.
      S_FILE: if (word_left == 0 && !feed) begin
        if (file_count == 0) screen <= SC_NOFILE;
        else begin
          header_ok <= logo_ok && hchk == header[8*29 +: 8];
          hchk_ok <= hchk == header[8*29 +: 8];
          crc_out <= ~crc;
          size_ok <= h_rom <= 8'd8 && file_count == (32'd32768 << h_rom[3:0]);
          screen <= SC_ROMRES;
        end
        state <= S_UI;
      end

      // ---------------------------------------------------- read the header
      S_SETTLE: begin
        timer <= timer + 1'b1;
        if (timer >= SETTLE_CYCLES) begin
          acc_clear <= 1;
          hi <= 0;
          state <= S_HDR;
        end
      end
      S_HDR: bus(0, 0, 16'h0100 + hi, 0, S_HDR_GOT);
      S_HDR_GOT: begin
        feed <= 1;
        feed_off <= 24'h100 + hi;
        feed_data <= rd_value;
        hi <= hi + 1'b1;
        if (hi == 79) begin
          timer <= 0;
          state <= S_HDR_END;
        end else state <= S_HDR;
      end
      S_HDR_END: begin
        timer <= timer + 1'b1;
        if (timer == 3) begin
          header_ok <= logo_ok && hchk == header[8*29 +: 8];
          hchk_ok <= hchk == header[8*29 +: 8];
          screen <= logo_ok && hchk == header[8*29 +: 8] ? SC_MENU : SC_NOCART;
          state <= S_RUMBLE;
        end
      end
      // Some flash cartridges power up with the motor on.
      S_RUMBLE: if (header_ok && m_rumble) bus(1, 0, 16'h4000, 0, S_UI);
                else state <= S_UI;

      // ----------------------------------------------------------- the menu
      S_UI: case (screen)
        SC_NOCART: if (pressed[4]) begin
          screen <= SC_WAIT;
          timer <= 0;
          state <= S_SETTLE;
        end
        SC_MENU: begin
          if (pressed[0]) cursor <= 0;
          if (pressed[1]) cursor <= 1;
          if (pressed[4]) begin
            if (!cursor && rom_supported) state <= S_ROM_BEGIN;
            if (cursor && sram_supported) screen <= SC_CONFIRM;
          end
        end
        SC_CONFIRM: begin
          if (pressed[5]) screen <= SC_MENU;
          else if (keys[14] && pressed[15]) state <= S_RAM_EN;
        end
        SC_ROMRES, SC_RAMRES: if (cart_mode && pressed[5]) screen <= SC_MENU;
        default: ;
      endcase

      // ---------------------------------------------------------- ROM check
      S_ROM_BEGIN: begin
        screen <= SC_ROMRUN;
        cancel <= 0;
        pass_no <= 0;
        bank <= 0;
        acc_clear <= 1;
        state <= S_ROM_BANK;
      end
      // Select the bank. Bank 0 (and MBC1's 20/40/60h) is read at 0000.
      S_ROM_BANK: begin
        off <= 0;
        if (m_mbc1) bus(1, 0, 16'h6000, {7'd0, mbc1_low}, S_ROM_M1);
        else state <= S_ROM_M1;
      end
      S_ROM_M1: begin
        if (m_mbc1) bus(1, 0, 16'h4000, {6'd0, bank[6:5]}, S_ROM_M2);
        else state <= S_ROM_M2;
      end
      S_ROM_M2: begin
        if (low_window || m_none) state <= S_ROM_READ;
        else if (m_mbc1) bus(1, 0, 16'h2000, {3'd0, bank[4:0]}, S_ROM_READ);
        else if (m_mbc2) bus(1, 0, 16'h2100, {4'd0, bank[3:0]}, S_ROM_READ);
        else if (m_mbc3) bus(1, 0, 16'h2000, bank[7:0], S_ROM_READ);
        else bus(1, 0, 16'h2000, bank[7:0], S_ROM_M3);
      end
      S_ROM_M3: bus(1, 0, 16'h3000, {7'd0, bank[8]}, S_ROM_READ);
      S_ROM_READ: begin
        if (cancel) begin
          screen <= SC_MENU;
          state <= S_UI;
        end else bus(0, 0, {1'b0, !low_window, off}, 0, S_ROM_GOT);
      end
      S_ROM_GOT: begin
        feed <= 1;
        feed_off <= {1'b0, bank, off};
        feed_data <= rd_value;
        off <= off + 1'b1;
        if (off == 14'h3FFF) begin
          if ({1'b0, bank} == rom_banks - 1'b1) begin
            timer <= 0;
            state <= S_ROM_PASS;
          end else begin
            bank <= bank + 1'b1;
            state <= S_ROM_BANK;
          end
        end else state <= S_ROM_READ;
      end
      S_ROM_PASS: begin
        timer <= timer + 1'b1;
        if (timer == 3) begin
          if (!pass_no) begin
            sum_first <= sum;
            crc_first <= crc;
            pass_no <= 1;
            bank <= 0;
            acc_clear <= 1;
            state <= S_ROM_BANK;
          end else begin
            reads_same <= sum == sum_first && crc == crc_first;
            crc_out <= ~crc;
            hchk_ok <= hchk == header[8*29 +: 8];
            screen <= SC_ROMRES;
            state <= S_UI;
          end
        end
      end

      // ---------------------------------------------------------- SRAM test
      S_RAM_EN: begin
        screen <= SC_RAMRUN;
        sram_step <= 0;
        sram_unstable <= 0;
        bad_bcd <= 0;
        first_bad <= 0;
        bad_bits <= 0;
        restore_bad <= 0;
        bus(1, 0, 16'h0000, 8'h0A, S_RAM_MODE);
      end
      S_RAM_MODE: begin
        if (m_mbc1) bus(1, 0, 16'h6000, 8'h01, S_RAM_STEP);
        else state <= S_RAM_STEP;
      end
      S_RAM_STEP: begin
        idx <= 0;
        state <= S_RAM_BANK;
      end
      S_RAM_BANK: begin
        copy_addr <= idx;
        if (idx[12:0] == 0 && (m_mbc1 || m_mbc3 || m_mbc5))
          bus(1, 0, 16'h4000, {4'd0, idx[16:13]}, S_RAM_FETCH);
        else state <= S_RAM_FETCH;
      end
      S_RAM_FETCH: state <= S_RAM_FETCH2;    // copy_addr settles
      S_RAM_FETCH2: state <= S_RAM_OP;       // copy_q is valid
      S_RAM_OP: bus(step_writes, 1, {3'b101, idx[12:0]}, step_value & ram_mask, S_RAM_CHECK);
      S_RAM_CHECK: begin
        if (sram_step == 0) begin
          copy_wd <= rd_value & ram_mask;
          copy_we <= 1;
        end else if (!step_writes && diff != 0) begin
          if (sram_step == 1) sram_unstable <= 1;
          else if (sram_step == 7) restore_bad <= 1;
          else begin
            if (bad_bcd == 0) first_bad <= idx;
            bad_bcd <= bcd_inc(bad_bcd);
            bad_bits <= bad_bits | diff;
          end
        end
        state <= S_RAM_NEXT;
      end
      S_RAM_NEXT: begin
        if (idx != ram_last) begin
          idx <= idx + 1'b1;
          state <= S_RAM_BANK;
        end else if (sram_step == 7 || (sram_step == 1 && sram_unstable)) begin
          state <= S_RAM_END1;     // an unstable read ends the test unwritten
        end else begin
          sram_step <= sram_step + 1'b1;
          state <= S_RAM_STEP;
        end
      end
      // Bank 0, mode 0, RAM disabled again.
      S_RAM_END1: begin
        if (m_mbc1 || m_mbc3 || m_mbc5) bus(1, 0, 16'h4000, 0, S_RAM_END2);
        else state <= S_RAM_END2;
      end
      S_RAM_END2: begin
        if (m_mbc1) bus(1, 0, 16'h6000, 0, S_RAM_END3);
        else state <= S_RAM_END3;
      end
      S_RAM_END3: bus(1, 0, 16'h0000, 0, S_RAM_DONE);
      S_RAM_DONE: begin
        screen <= SC_RAMRES;
        state <= S_UI;
      end

      S_WAIT: if (op_done) state <= ret;
      default: state <= S_BOOT;
    endcase
  end
endmodule
