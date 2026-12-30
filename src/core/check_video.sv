// Text of one screen row (26 characters). Kept apart from the pixel logic so
// that simulation can print the screens.
module check_text (
  input wire [4:0]   row,
  input wire [3:0]   screen,
  input wire         cart_mode, cursor,
  input wire [255:0] header,
  input wire         header_ok, hchk_ok, reads_same, size_ok,
  input wire [15:0]  sum,
  input wire [31:0]  crc,
  input wire         rom_supported, sram_supported, has_ram, pass_no,
  input wire [3:0]   progress,
  input wire [2:0]   sram_step,
  input wire         sram_unstable,
  input wire [23:0]  bad_bcd,
  input wire [16:0]  first_bad,
  input wire [7:0]   bad_bits,
  input wire         restore_bad,
  output reg [207:0] line
);
  function automatic [7:0] hex(input [3:0] n);
    hex = n < 10 ? 8'd48 + n : 8'd55 + n;
  endfunction
  function automatic [31:0] hex4(input [15:0] v);
    hex4 = {hex(v[15:12]), hex(v[11:8]), hex(v[7:4]), hex(v[3:0])};
  endfunction
  function automatic [47:0] mapper(input [7:0] n);
    case (n)
      0,8,9: mapper="ROM   ";
      1,2,3: mapper="MBC1  ";
      5,6: mapper="MBC2  ";
      15,16,17,18,19: mapper="MBC3  ";
      25,26,27,28,29,30: mapper="MBC5  ";
      32: mapper="MBC6  ";
      34: mapper="MBC7  ";
      11,12,13: mapper="MMM01 ";
      252: mapper="CAMERA";
      253: mapper="TAMA5 ";
      254: mapper="HUC3  ";
      255: mapper="HUC1  ";
      default: mapper="OTHER ";
    endcase
  endfunction
  function automatic [31:0] romsize(input [7:0] n);
    case (n)
      0: romsize="32K "; 1: romsize="64K "; 2: romsize="128K";
      3: romsize="256K"; 4: romsize="512K"; 5: romsize="1M  ";
      6: romsize="2M  "; 7: romsize="4M  "; 8: romsize="8M  ";
      default: romsize="????";
    endcase
  endfunction
  function automatic [31:0] ramsize(input [7:0] n, input [7:0] kind);
    if (kind == 5 || kind == 6) ramsize="512 ";
    else case (n)
      0: ramsize="0   "; 1: ramsize="2K  "; 2: ramsize="8K  ";
      3: ramsize="32K "; 4: ramsize="128K"; 5: ramsize="64K ";
      default: ramsize="????";
    endcase
  endfunction

  wire [7:0] kind = header[8*23 +: 8];
  reg [127:0] title;
  reg [127:0] bar;
  integer i;
  reg [7:0] c;
  always @* begin
    for (i = 0; i < 16; i = i + 1) begin
      c = header[(4 + i)*8 +: 8];
      title[127 - i*8 -: 8] = c < 32 || c > 126 ? 8'd32 : c;
      bar[127 - i*8 -: 8] = i <= progress ? ">" : ".";
    end
  end

  localparam SC_WAIT = 0, SC_NOCART = 1, SC_MENU = 2, SC_CONFIRM = 3,
             SC_ROMRUN = 4, SC_ROMRES = 5, SC_RAMRUN = 6, SC_RAMRES = 7,
             SC_NOFILE = 8;
  wire show_header = screen != SC_WAIT && screen != SC_NOCART && screen != SC_NOFILE;

  always @* begin
    line = "                          ";
    case (row)
      0: line = "CARTRIDGE CHECK           ";
      2: if (screen != SC_WAIT) line = cart_mode ? "SOURCE: CARTRIDGE         " : "SOURCE: ROM FILE          ";
      3: if (show_header) line = {title, "          "};
      4: if (show_header) line = {mapper(kind), "ROM:", romsize(header[8*24 +: 8]), " RAM:", ramsize(header[8*25 +: 8], kind), "   "};
      default: case (screen)
        SC_WAIT: if (row == 8) line = "READING...                ";
        SC_NOFILE: if (row == 8) line = "NO ROM FILE               ";
        SC_NOCART: case (row)
          8: line = "NO VALID CARTRIDGE        ";
          10: line = "CLEAN THE CONTACTS        ";
          16: line = "A: RETRY                  ";
          default: ;
        endcase
        SC_MENU: case (row)
          7: line = !rom_supported ? (cursor ? "  ROM CHECK  UNSUPPORTED  " : "> ROM CHECK  UNSUPPORTED  ")
                                   : (cursor ? "  ROM CHECK               " : "> ROM CHECK               ");
          9: line = !has_ram ? (cursor ? "> SRAM TEST  NO RAM       " : "  SRAM TEST  NO RAM       ") :
                    !sram_supported ? (cursor ? "> SRAM TEST  UNSUPPORTED  " : "  SRAM TEST  UNSUPPORTED  ") :
                    (cursor ? "> SRAM TEST               " : "  SRAM TEST               ");
          16: line = "A: RUN                    ";
          default: ;
        endcase
        SC_CONFIRM: case (row)
          6: line = "SRAM TEST OVERWRITES THE  ";
          7: line = "SAVE, THEN WRITES IT BACK.";
          9: line = "BACK UP YOUR SAVE FIRST.  ";
          11: line = "DO NOT QUIT OR POWER OFF  ";
          12: line = "WHILE IT IS RUNNING.      ";
          15: line = "HOLD SELECT, PRESS START  ";
          16: line = "B: CANCEL                 ";
          default: ;
        endcase
        SC_ROMRUN: case (row)
          8: line = pass_no ? "CHECKING ROM  READ 2 OF 2 " : "CHECKING ROM  READ 1 OF 2 ";
          10: line = {bar, "          "};
          16: line = "B: CANCEL                 ";
          default: ;
        endcase
        SC_ROMRES: case (row)
          6: line = !header_ok ? "HEADER: BAD               " : "HEADER: OK                ";
          8: line = sum == {header[8*30 +: 8], header[8*31 +: 8]} ? "ROM CHECKSUM: MATCH       " : "ROM CHECKSUM: DIFFERENT   ";
          9: line = {" HEADER ", hex4({header[8*30 +: 8], header[8*31 +: 8]}), "  DATA ", hex4(sum), "   "};
          11: line = {"CRC32: ", hex4(crc[31:16]), hex4(crc[15:0]), "           "};
          13: line = !cart_mode ? (size_ok ? "FILE SIZE: OK             " : "FILE SIZE: WRONG          ")
                                : (reads_same ? "TWO READS: SAME           " : "TWO READS: DIFFERENT      ");
          14: if (cart_mode && !reads_same) line = "CLEAN THE CONTACTS        ";
          16: line = cart_mode ? "B: BACK                   " : "MENU: QUIT                ";
          default: ;
        endcase
        SC_RAMRUN: case (row)
          8: line = {"TESTING SRAM  STEP ", hex({1'b0, sram_step} + 4'd1), " OF 8 "};
          10: line = {bar, "          "};
          12: line = "DO NOT QUIT OR POWER OFF  ";
          default: ;
        endcase
        SC_RAMRES: case (row)
          6: line = sram_unstable ? "SRAM: UNSTABLE READS      " :
                    bad_bcd != 0 ? "SRAM: ERRORS FOUND        " : "SRAM: PASS                ";
          8: line = sram_unstable ? "NOTHING WAS WRITTEN.      " :
                    {"BAD BYTES: ", hex(bad_bcd[23:20]), hex(bad_bcd[19:16]), hex(bad_bcd[15:12]), hex(bad_bcd[11:8]), hex(bad_bcd[7:4]), hex(bad_bcd[3:0]), "         "};
          9: if (sram_unstable) line = "CLEAN THE CONTACTS        ";
             else if (bad_bcd != 0) line = {"FIRST AT: ", hex({3'd0, first_bad[16]}), hex4(first_bad[15:0]), "           "};
          10: if (bad_bcd != 0) line = {"BAD BITS: ", bad_bits[7] ? "7" : "-", bad_bits[6] ? "6" : "-", bad_bits[5] ? "5" : "-", bad_bits[4] ? "4" : "-",
                                        bad_bits[3] ? "3" : "-", bad_bits[2] ? "2" : "-", bad_bits[1] ? "1" : "-", bad_bits[0] ? "0" : "-", "        "};
          12: if (!sram_unstable) line = restore_bad ? "SAVE RESTORE: FAILED      " : "SAVE RESTORE: OK          ";
          13: if (restore_bad) line = "RESTORE YOUR BACKUP.      ";
          16: line = "B: BACK                   ";
          default: ;
        endcase
        default: ;
      endcase
    endcase
  end
endmodule

// 160x144 text display.
module check_video (
  input wire clk, reset,
  output wire [4:0] row,
  input wire [207:0] line,
  input wire alert,
  output reg [23:0] rgb,
  output wire de, hs, vs
);
  reg [8:0] x = 0, y = 0;
  always @(posedge clk) begin
    if (reset) begin x <= 0; y <= 0; end
    else if (x == 424) begin
      x <= 0;
      if (y == 263) y <= 0; else y <= y + 1'b1;
    end else x <= x + 1'b1;
  end
  assign de = x >= 57 && x < 217 && y >= 105 && y < 249;
  assign hs = x == 0 && y != 0;
  assign vs = x == 0 && y == 0;
  wire [7:0] px = x - 57, py = y - 105;
  assign row = py[7:3];
  reg [4:0] column = 0;
  reg [2:0] glyph_x = 0;
  always @(posedge clk) begin
    if (x == 58) begin column <= 0; glyph_x <= 0; end
    else if (x >= 59 && x < 217) begin
      if (glyph_x == 5) begin glyph_x <= 0; column <= column + 1'b1; end
      else glyph_x <= glyph_x + 1'b1;
    end
  end

  function automatic [34:0] glyph(input [7:0] c);
    reg [7:0] upper;
    begin
      upper = (c >= "a" && c <= "z") ? c-8'd32 : c;
      case(upper)
        8'd32: glyph=35'h000000000;
        8'd65: glyph=35'h3a31fc631;
        8'd66: glyph=35'h7a31f463e;
        8'd67: glyph=35'h3e108420f;
        8'd68: glyph=35'h7a318c63e;
        8'd69: glyph=35'h7e10f421f;
        8'd70: glyph=35'h7e10f4210;
        8'd71: glyph=35'h3e10bc62f;
        8'd72: glyph=35'h4631fc631;
        8'd73: glyph=35'h38842108e;
        8'd74: glyph=35'h1c4210a4c;
        8'd75: glyph=35'h4654c5251;
        8'd76: glyph=35'h42108421f;
        8'd77: glyph=35'h4775ac631;
        8'd78: glyph=35'h4739ace71;
        8'd79: glyph=35'h3a318c62e;
        8'd80: glyph=35'h7a31f4210;
        8'd81: glyph=35'h3a318d64d;
        8'd82: glyph=35'h7a31f5251;
        8'd83: glyph=35'h3e107043e;
        8'd84: glyph=35'h7c8421084;
        8'd85: glyph=35'h46318c62e;
        8'd86: glyph=35'h46318c544;
        8'd87: glyph=35'h4631ad6aa;
        8'd88: glyph=35'h462a22a31;
        8'd89: glyph=35'h462a21084;
        8'd90: glyph=35'h7c222221f;
        8'd48: glyph=35'h3a33ae62e;
        8'd49: glyph=35'h11842108e;
        8'd50: glyph=35'h3a211111f;
        8'd51: glyph=35'h78217043e;
        8'd52: glyph=35'h08ca97c42;
        8'd53: glyph=35'h7e10f043e;
        8'd54: glyph=35'h3a10f462e;
        8'd55: glyph=35'h7c2222108;
        8'd56: glyph=35'h3a317462e;
        8'd57: glyph=35'h3a317842e;
        8'd58: glyph=35'h008401080;
        8'd46: glyph=35'h000000084;
        8'd47: glyph=35'h042222210;
        8'd45: glyph=35'h0000f8000;
        8'd43: glyph=35'h0084f9080;
        8'd62: glyph=35'h410411110;
        8'd63: glyph=35'h3a2111004;
        8'd44: glyph=35'h000000088;
        default: glyph=0;
      endcase
    end
  endfunction
  reg [34:0] pixels;
  always @* begin
    pixels = glyph(line[207 - column*8 -: 8]);
    rgb = 24'h101820;
    if (de && px >= 2 && px < 158 && glyph_x < 5 && py[2:0] < 7 && pixels[34 - py[2:0]*5 - glyph_x]) begin
      rgb = 24'he8edf2;
      if (row == 0) rgb = 24'h65dbb0;
      if (alert && row >= 6 && row < 15) rgb = 24'hffbc55;
    end
    if (!de) rgb = 0;
  end
endmodule
