----------------------------------------------------------------------------------
-- sd_card.vhd : SD kart (SD modu, 4-bit, 25 MHz)
--   SD-1: baslatma
--   SD-3: radar akisini CMD25 ile karta yazma
--   SD-4: ayar sektoru + segmentli kayit (guc kesilse de kayit kaybolmaz)
--
-- Kart yerlesimi (512 bayt sektor):
--   CFG_SECTOR (2040)  ayar: Radar Studio "Karti hazirla" yazar
--       0..7   "CKRADAR1"
--       8..31  24 baytlik radar paketi (USB'den gelenle ayni)
--       32     bayraklar: bit0 PPS bekle, bit1 USB modunda da kaydet
--       36..39 kart kimligi (rastgele, her hazirlamada yeni)
--       40..43 segment sayisi (kart boyuna gore)
--   REC_SECTOR (2048)'den itibaren SEG_BLOCKS (32768 = 16 MB) bloklik
--   segmentler. Her segmentin ilk blogu baslik:
--       0..7   "CKSEG001"  (kayit sonu blogu: "CKRECEND")
--       8..11  kart kimligi    12..15 oturum (her acilista +1)
--       16..19 kayit no        20..23 segment no (kayit icinde)
--       24     mod (0 USB, 1 SD)
--       28..51 o kaydin 24 baytlik radar paketi
--       52..55 kayit sonu: veri blogu sayisi    56 bit0: FIFO tasti
--   Geri kalan bloklar ham radar akisi (USB'deki baytlarla ayni).
--
-- Acilista: kart tanima -> ayar sektorunu oku -> segment basliklarini
-- tara (ayni kimlik, oturum azalmayan) -> ilk bos segmentten devam.
-- Guc kesilirse yarim segment kalir; sonraki acilis bir sonrakinden
-- baslar, onceki kayitlar korunur. Kayit kapanirken (akis durdu, ayar
-- degisti ya da kayit izni gitti) son blok FF ile doldurulur, "CKRECEND"
-- yazilir, CMD12. Sonraki kayit yeni segmentten baslar.
--
-- Kayit izni: ayar gecerli ve (SD modu ya da bayrak bit1) ve kart dolu
-- degil. Hazirlanmamis karta hic yazilmaz.
--
-- Saat: clk = 100 MHz. SD_CLK: tanima 100M/DIV_ID (400 kHz), veri
-- 100M/DIV_TX (25 MHz). Host CMD/DAT'i dusen kenarda degistirir, kart
-- yukselen kenarda okur; okumalar dusen kenar aninda 2-FF'ten (yukselen
-- kenardaki deger).
----------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
-- Xilinx XPM: async FIFO (IP olusturmaya gerek yok)
library xpm;
use xpm.vcomponents.all;

entity sd_card is
    generic (
        DIV_ID     : integer := 250;          -- 400 kHz (tanima)
        DIV_TX     : integer := 4;            -- 25 MHz (veri)
        WAIT_PWR   : integer := 25_000_000;   -- kart takilinca 250 ms
        CFG_SECTOR : integer := 2040;
        REC_SECTOR : integer := 2048;
        SEG_BLOCKS : integer := 32768;        -- 16 MB segment
        IDLE_END   : integer := 50_000_000    -- akis 0.5 s durursa kapat
    );
    port (
        clk       : in    std_logic;     -- 100 MHz
        reset_n   : in    std_logic;
        card_det  : in    std_logic;     -- 0: kart takili, 1: yok
        -- radar akisi (control.vhd'nin USB FIFO'suna yazdigi kelimeler)
        s_clk     : in    std_logic;     -- 40 MHz
        s_data    : in    std_logic_vector(31 downto 0);
        s_wen     : in    std_logic;
        -- sd_boot / top'tan (40 MHz alani, burada senkronlanir)
        sd_mode   : in    std_logic;     -- 1: USB yok, karttaki ayarla
        rec_new_t : in    std_logic;     -- her degisim: yeni ayar geldi
        cfg_used  : in    std_logic_vector(191 downto 0); -- basliga
        -- karttaki ayar (sd_boot'a)
        cfg_valid : out   std_logic;
        cfg_pkt   : out   std_logic_vector(191 downto 0);
        cfg_flags : out   std_logic_vector(7 downto 0);
        sd_clk    : out   std_logic;
        sd_cmd    : inout std_logic;
        sd_dat    : inout std_logic_vector(3 downto 0);
        init_err  : out   std_logic;     -- 1: kart hatasi
        err_step  : out   std_logic_vector(3 downto 0);
        writing   : out   std_logic;     -- 1: kayit acik
        blk_cnt   : out   std_logic_vector(23 downto 0); -- yazilan blok
        ovf       : out   std_logic;     -- 1: FIFO tasti (veri kaybi)
        dbg_state : out   std_logic_vector(4 downto 0)   -- ILA icin
    );
end sd_card;

architecture rtl of sd_card is

    -- saat bolucu: rise / fall darbeleri
    signal div_max : integer range 1 to 1023 := DIV_ID;
    signal div_cnt : integer range 0 to 1023 := 0;
    signal clk_q   : std_logic := '0';
    signal rise    : std_logic := '0';
    signal fall    : std_logic := '0';

    -- komut gonderme / cevap alma
    type c_state_t is (C_IDLE, C_SEND, C_WAIT, C_RECV, C_DONE);
    signal c_state  : c_state_t := C_IDLE;
    signal c_go     : std_logic := '0';
    signal c_frame  : std_logic_vector(47 downto 0);
    signal c_bits   : integer range 0 to 136 := 0;
    signal c_rlen   : integer range 0 to 136 := 0;  -- 0: cevap yok
    signal c_resp   : std_logic_vector(135 downto 0) := (others => '0');
    signal c_tmo    : integer range 0 to 255 := 0;
    signal c_ok     : std_logic := '0';
    signal c_busy   : std_logic := '0';
    signal cmd_oe   : std_logic := '0';
    signal cmd_out  : std_logic := '1';
    signal cmd_s    : std_logic_vector(1 downto 0) := "11";
    signal dat_s1   : std_logic_vector(3 downto 0) := "1111";
    signal dat_s2   : std_logic_vector(3 downto 0) := "1111";
    signal cd_s     : std_logic_vector(1 downto 0) := "11";
    signal run      : std_logic := '0';   -- 0: sifirla

    -- veri hatti motoru: 512 baytlik blok yaz (FIFO ya da baslik) / oku
    type d_state_t is (D_IDLE, D_WSTART, D_WDATA, D_WCRC, D_WEND, D_WREL,
                       D_WSTAT, D_WSBITS, D_WBUSY,
                       D_RWAIT, D_RDATA, D_RCRC, D_DONE);
    signal d_state  : d_state_t := D_IDLE;
    signal d_go     : std_logic := '0';
    signal d_wr     : std_logic := '1';   -- 1 yaz, 0 oku
    signal d_meta   : std_logic_vector(1 downto 0) := "00"; -- 00 veri,
                                          -- 01 segment basligi, 10 son
    signal d_lim    : integer range 0 to 128 := 128; -- FIFO'dan en fazla
    signal d_taken  : integer range 0 to 128 := 0;
    signal d_busy   : std_logic := '0';
    signal d_ok     : std_logic := '0';
    signal d_n      : integer range 0 to 1023 := 0;   -- nibble sirasi
    signal d_k      : integer range 0 to 16 := 0;
    signal d_tmo    : integer range 0 to 8_000_000 := 0;
    signal d_stat   : std_logic_vector(2 downto 0) := "000";
    signal d_rerr   : std_logic := '0';   -- okuma CRC hatasi
    signal dat_oe   : std_logic := '0';
    signal dat_out  : std_logic_vector(3 downto 0) := "1111";
    type crc4_t is array (0 to 3) of std_logic_vector(15 downto 0);
    signal crc      : crc4_t := (others => (others => '0'));
    signal w_sh     : std_logic_vector(31 downto 0) := (others => '1');
    -- okunan blogun ilk 48 bayti (ayar / segment basligi icin yeter)
    signal rd_buf   : std_logic_vector(383 downto 0) := (others => '0');

    -- akis FIFO'su: 64K x 32 bit = 256 KB (7.8 MB/s'de ~33 ms tampon)
    signal f_dout   : std_logic_vector(31 downto 0);
    signal f_empty  : std_logic;
    signal f_rd     : std_logic := '0';
    signal f_cnt    : std_logic_vector(16 downto 0);
    signal f_full   : std_logic;
    signal f_wbusy  : std_logic;
    signal f_rst    : std_logic;
    signal f_wen    : std_logic;
    signal s_ovf    : std_logic := '0';   -- s_clk alaninda, yapiskan
    signal ok_w     : std_logic_vector(1 downto 0) := "00"; -- rec_ok@s_clk

    -- ayar (karttan)
    signal s_cfg_ok : std_logic := '0';
    signal s_pkt    : std_logic_vector(191 downto 0) := (others => '0');
    signal s_flags  : std_logic_vector(7 downto 0) := (others => '0');
    signal card_id  : std_logic_vector(31 downto 0) := (others => '0');
    signal max_seg  : unsigned(31 downto 0) := (others => '0');

    -- kayit durumu
    signal seg_k    : unsigned(31 downto 0) := (others => '0'); -- segment
    signal sess     : unsigned(31 downto 0) := (others => '0');
    signal rec_no   : unsigned(31 downto 0) := (others => '0');
    signal seg_no   : unsigned(31 downto 0) := (others => '0');
    signal sector   : unsigned(31 downto 0) := (others => '0');
    signal in_seg   : integer range 0 to SEG_BLOCKS := 0;
    signal data_blk : unsigned(31 downto 0) := (others => '0');
    signal s_blk    : unsigned(23 downto 0) := (others => '0');
    signal idle     : integer range 0 to IDLE_END := 0;
    signal full     : std_logic := '0';
    signal rec_ok   : std_logic := '0';
    signal new_req  : std_logic := '0';
    signal mode_s   : std_logic_vector(1 downto 0) := "00";
    signal new_s    : std_logic_vector(2 downto 0) := "000";
    signal hdr_pkt  : std_logic_vector(191 downto 0) := (others => '0');
    signal hdr_mode : std_logic := '0';

    -- baslatma / kayit adimlari
    type i_state_t is (I_PWR, I_CLK74, I_CMD0, I_CMD8, I_CMD55, I_ACMD41,
                       I_CMD2, I_CMD3, I_FAST, I_CMD7, I_BUSY,
                       I_CMD55B, I_ACMD6, I_ERR,
                       I_CFG_C, I_CFG_D, I_SCAN, I_SCAN_C, I_SCAN_D,
                       I_READY, I_W_CMD25, I_W_NEXT, I_W_HDR, I_W_BLK,
                       I_W_LAST, I_W_END, I_W_CMD12, I_W_BUSY);
    signal i_state  : i_state_t := I_PWR;
    signal i_wait   : integer range 0 to 100_000_000 := 0;
    signal i_tries  : integer range 0 to 4095 := 0;
    signal s_rca    : std_logic_vector(15 downto 0) := (others => '0');
    signal s_err    : std_logic_vector(3 downto 0) := (others => '0');
    signal rst_s    : std_logic_vector(1 downto 0) := "00";

    constant MAGIC_CFG : std_logic_vector(63 downto 0) := x"434B524144415231"; -- CKRADAR1
    constant MAGIC_SEG : std_logic_vector(63 downto 0) := x"434B534547303031"; -- CKSEG001
    constant MAGIC_END : std_logic_vector(63 downto 0) := x"434B524543454E44"; -- CKRECEND

    -- CRC7 (x^7 + x^3 + 1), 40 bitlik komut icin
    function crc7(d : std_logic_vector(39 downto 0))
        return std_logic_vector is
        variable c : std_logic_vector(6 downto 0) := (others => '0');
        variable fb : std_logic;
    begin
        for i in 39 downto 0 loop
            fb := d(i) xor c(6);
            c  := c(5 downto 0) & '0';
            if fb = '1' then
                c := c xor "0001001";
            end if;
        end loop;
        return c;
    end function;

    -- 48 bit komut: 0 1 index(6) arg(32) crc7 1
    function frame(idx : integer; arg : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable h : std_logic_vector(39 downto 0);
    begin
        h := "01" & std_logic_vector(to_unsigned(idx, 6)) & arg;
        return h & crc7(h) & '1';
    end function;

    -- CRC16 (x^16 + x^12 + x^5 + 1), bir bit ekle
    function crc16(c : std_logic_vector(15 downto 0); d : std_logic)
        return std_logic_vector is
        variable r : std_logic_vector(15 downto 0);
    begin
        r := c(14 downto 0) & '0';
        if (c(15) xor d) = '1' then
            r := r xor x"1021";
        end if;
        return r;
    end function;

    -- okunan bloktaki i. bayttan baslayan 32 bit (big-endian)
    function rd32(b : std_logic_vector(383 downto 0); i : integer)
        return std_logic_vector is
    begin
        return b(383 - 8 * i downto 352 - 8 * i);
    end function;

begin

    sd_clk  <= clk_q;
    sd_cmd  <= cmd_out when cmd_oe = '1' else 'Z';
    -- DAT sadece yazarken surulur (bosta pull-up ile 1)
    sd_dat  <= dat_out when dat_oe = '1' else (others => 'Z');
    writing <= '1' when i_state_t'pos(i_state) > i_state_t'pos(I_READY)
               else '0';
    blk_cnt <= std_logic_vector(s_blk);
    ovf     <= s_ovf;
    err_step  <= s_err;
    init_err  <= '1' when i_state = I_ERR else '0';
    cfg_valid <= s_cfg_ok;
    cfg_pkt   <= s_pkt;
    cfg_flags <= s_flags;
    -- adim numarasi (hex): I_PWR=00 .. I_ACMD6=0C, I_ERR=0D,
    -- I_CFG_C=0E, I_CFG_D=0F, I_SCAN=10, I_SCAN_C=11, I_SCAN_D=12,
    -- I_READY=13, I_W_CMD25=14, I_W_NEXT=15, I_W_HDR=16, I_W_BLK=17,
    -- I_W_LAST=18, I_W_END=19, I_W_CMD12=1A, I_W_BUSY=1B
    dbg_state <= std_logic_vector(
                     to_unsigned(i_state_t'pos(i_state), 5));
    -- kart takili (cd=0) ve reset yoksa calis
    run <= rst_s(1) and not cd_s(1);

    -- kayit izni: ayar gecerli, (SD modu ya da bit1), kart dolu degil
    rec_ok <= '1' when s_cfg_ok = '1' and full = '0'
                   and (mode_s(1) = '1' or s_flags(1) = '1')
                   and i_state_t'pos(i_state) >= i_state_t'pos(I_READY)
              else '0';

    ----------------------------------------------------------------
    -- akis FIFO'su (40 MHz -> 100 MHz). Kayit izni yokken yazilmaz.
    -- Doluysa kelime atilir, ovf = 1.
    ----------------------------------------------------------------
    f_rst <= not reset_n;
    f_wen <= s_wen and ok_w(1) and not f_wbusy;

    fifo_i : xpm_fifo_async
    generic map (
        FIFO_MEMORY_TYPE    => "block",
        FIFO_WRITE_DEPTH    => 65536,
        WRITE_DATA_WIDTH    => 32,
        READ_DATA_WIDTH     => 32,
        READ_MODE           => "fwft",
        FIFO_READ_LATENCY   => 0,
        RD_DATA_COUNT_WIDTH => 17,
        WR_DATA_COUNT_WIDTH => 17,
        USE_ADV_FEATURES    => "0400",   -- rd_data_count
        CDC_SYNC_STAGES     => 2
    )
    port map (
        rst           => f_rst,
        wr_clk        => s_clk,
        wr_en         => f_wen,
        din           => s_data,
        full          => f_full,
        wr_rst_busy   => f_wbusy,
        rd_clk        => clk,
        rd_en         => f_rd,
        dout          => f_dout,
        empty         => f_empty,
        rd_data_count => f_cnt,
        sleep         => '0',
        injectsbiterr => '0',
        injectdbiterr => '0'
    );

    -- s_clk alani: kayit izni (2-FF) ve tasma bayragi
    sclk_p : process(s_clk)
    begin
        if rising_edge(s_clk) then
            ok_w <= ok_w(0) & rec_ok;
            if reset_n = '0' then
                s_ovf <= '0';
            elsif s_wen = '1' and ok_w(1) = '1' and f_full = '1' then
                s_ovf <= '1';
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- SD_CLK: div_max/2 clk'de bir yari periyot
    ----------------------------------------------------------------
    clkgen : process(clk)
    begin
        if rising_edge(clk) then
            rise <= '0';
            fall <= '0';
            if div_cnt >= div_max / 2 - 1 then
                div_cnt <= 0;
                clk_q   <= not clk_q;
                if clk_q = '0' then
                    rise <= '1';
                else
                    fall <= '1';
                end if;
            else
                div_cnt <= div_cnt + 1;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- komut motoru: c_go ile c_frame gonderir, c_rlen bit cevap alir
    ----------------------------------------------------------------
    cmdeng : process(clk)
    begin
        if rising_edge(clk) then
            -- to_x01: pull-up'li hatlar simde 'H' gorunur
            cmd_s  <= cmd_s(0) & to_x01(sd_cmd);
            dat_s1 <= to_x01(sd_dat);
            dat_s2 <= dat_s1;
            cd_s   <= cd_s(0) & to_x01(card_det);

            if run = '0' then
                c_state <= C_IDLE;
                cmd_oe  <= '0';
                cmd_out <= '1';
                c_busy  <= '0';
            else
                case c_state is

                    when C_IDLE =>
                        if c_go = '1' then
                            c_busy  <= '1';
                            c_ok    <= '0';
                            c_bits  <= 0;
                            c_state <= C_SEND;
                        end if;

                    -- dusen kenarda bir bit cikar (MSB once)
                    when C_SEND =>
                        if fall = '1' then
                            if c_bits = 48 then
                                cmd_oe <= '0';
                                cmd_out <= '1';
                                c_bits <= 0;
                                c_tmo  <= 0;
                                if c_rlen = 0 then
                                    c_state <= C_DONE;
                                else
                                    c_state <= C_WAIT;
                                end if;
                            else
                                cmd_oe  <= '1';
                                cmd_out <= c_frame(47 - c_bits);
                                c_bits  <= c_bits + 1;
                            end if;
                        end if;

                    -- cevabin baslangic biti (0) icin en fazla 255 saat
                    when C_WAIT =>
                        if fall = '1' then
                            if cmd_s(1) = '0' then
                                c_resp  <= (others => '0');
                                c_bits  <= 1;
                                c_state <= C_RECV;
                            elsif c_tmo = 255 then
                                c_tmo   <= 0;
                                c_state <= C_DONE;   -- c_ok = 0
                            else
                                c_tmo <= c_tmo + 1;
                            end if;
                        end if;

                    -- kalan bitleri kaydirarak al
                    when C_RECV =>
                        if fall = '1' then
                            c_resp <= c_resp(134 downto 0) & cmd_s(1);
                            if c_bits = c_rlen - 1 then
                                c_ok    <= '1';
                                c_tmo   <= 0;
                                c_state <= C_DONE;
                            else
                                c_bits <= c_bits + 1;
                            end if;
                        end if;

                    -- komutlar arasi en az 8 saat (Nrc), sonra bitti
                    when C_DONE =>
                        if fall = '1' then
                            if c_tmo = 8 then
                                if c_rlen = 0 then
                                    c_ok <= '1';
                                end if;
                                c_busy  <= '0';
                                c_state <= C_IDLE;
                            else
                                c_tmo <= c_tmo + 1;
                            end if;
                        end if;

                end case;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- veri motoru
    --  yazma (d_wr=1): 128 kelime. d_meta=00: FIFO'dan (biterse FF
    --    dolgu), 01/10: segment basligi / kayit sonu blogu (asagida).
    --    Kelime MSB once: bit31..28 ilk nibble (USB bayt sirasi).
    --  okuma (d_wr=0): 1024 nibble, ilk 48 bayt rd_buf'a; CRC16 kontrol.
    -- Her hat (DAT3..0) kendi CRC16'sini tasir. Cikislar dusen kenarda,
    -- okumalar dat_s2'den (yukselen kenardaki deger).
    ----------------------------------------------------------------
    dateng : process(clk)
        variable nib : std_logic_vector(3 downto 0);
        variable c   : crc4_t;
        variable w   : std_logic_vector(31 downto 0);
        variable m   : std_logic_vector(31 downto 0);
        variable e   : std_logic;
    begin
        if rising_edge(clk) then
            f_rd <= '0';
            if run = '0' then
                d_state <= D_IDLE;
                d_busy  <= '0';
                dat_oe  <= '0';
                dat_out <= "1111";
            else
                case d_state is

                    when D_IDLE =>
                        if d_go = '1' then
                            d_busy <= '1';
                            d_ok   <= '0';
                            d_rerr <= '0';
                            d_n    <= 0;
                            d_k    <= 0;
                            d_tmo  <= 0;
                            d_taken <= 0;
                            crc    <= (others => (others => '0'));
                            if d_wr = '1' then
                                d_state <= D_WSTART;
                            else
                                d_state <= D_RWAIT;
                            end if;
                        end if;

                    -- yazma: baslangic biti (4 hat 0)
                    when D_WSTART =>
                        if fall = '1' then
                            dat_oe  <= '1';
                            dat_out <= "0000";
                            d_state <= D_WDATA;
                        end if;

                    -- 1024 nibble, CRC'ler ayni anda. Her 8 nibble'da bir
                    -- yeni kelime
                    when D_WDATA =>
                        if fall = '1' then
                            if d_n mod 8 = 0 then
                                if d_meta /= "00" then
                                    -- baslik blogu: kelime no = d_n / 8
                                    case d_n / 8 is
                                        when 0 =>
                                            if d_meta = "01" then
                                                m := MAGIC_SEG(63 downto 32);
                                            else
                                                m := MAGIC_END(63 downto 32);
                                            end if;
                                        when 1 =>
                                            if d_meta = "01" then
                                                m := MAGIC_SEG(31 downto 0);
                                            else
                                                m := MAGIC_END(31 downto 0);
                                            end if;
                                        when 2  => m := card_id;
                                        when 3  => m := std_logic_vector(sess);
                                        when 4  => m := std_logic_vector(rec_no);
                                        when 5  => m := std_logic_vector(seg_no);
                                        when 6  => m := "0000000" & hdr_mode
                                                        & x"000000";
                                        when 7  => m := hdr_pkt(191 downto 160);
                                        when 8  => m := hdr_pkt(159 downto 128);
                                        when 9  => m := hdr_pkt(127 downto 96);
                                        when 10 => m := hdr_pkt(95 downto 64);
                                        when 11 => m := hdr_pkt(63 downto 32);
                                        when 12 => m := hdr_pkt(31 downto 0);
                                        when 13 => m := std_logic_vector(data_blk);
                                        when 14 => m := "0000000" & s_ovf
                                                        & x"000000";
                                        when others => m := (others => '0');
                                    end case;
                                    w := m;
                                elsif f_empty = '0' and d_taken < d_lim then
                                    w    := f_dout;
                                    f_rd <= '1';
                                    d_taken <= d_taken + 1;
                                else
                                    w := (others => '1');   -- doldurma
                                end if;
                            else
                                w := w_sh;
                            end if;
                            nib  := w(31 downto 28);
                            w_sh <= w(27 downto 0) & "1111";
                            dat_out <= nib;
                            for i in 0 to 3 loop
                                c(i) := crc16(crc(i), nib(i));
                            end loop;
                            crc <= c;
                            if d_n = 1023 then
                                d_state <= D_WCRC;
                            else
                                d_n <= d_n + 1;
                            end if;
                        end if;

                    -- her hat kendi CRC16'sini MSB once gonderir
                    when D_WCRC =>
                        if fall = '1' then
                            for i in 0 to 3 loop
                                dat_out(i) <= crc(i)(15);
                                c(i) := crc(i)(14 downto 0) & '0';
                            end loop;
                            crc <= c;
                            if d_k = 15 then
                                d_state <= D_WEND;
                            else
                                d_k <= d_k + 1;
                            end if;
                        end if;

                    when D_WEND =>
                        if fall = '1' then
                            dat_out <= "1111";
                            d_state <= D_WREL;
                        end if;

                    when D_WREL =>
                        if fall = '1' then
                            dat_oe  <= '0';
                            d_state <= D_WSTAT;
                        end if;

                    -- kart DAT0'da CRC durumu verir: 0 xxx 1 (010 = kabul)
                    when D_WSTAT =>
                        if fall = '1' then
                            if dat_s2(0) = '0' then
                                d_k     <= 0;
                                d_state <= D_WSBITS;
                            elsif d_tmo = 64 then
                                d_state <= D_DONE;      -- d_ok = 0
                            else
                                d_tmo <= d_tmo + 1;
                            end if;
                        end if;

                    when D_WSBITS =>
                        if fall = '1' then
                            d_stat <= d_stat(1 downto 0) & dat_s2(0);
                            if d_k = 2 then
                                d_tmo   <= 0;
                                d_state <= D_WBUSY;
                            else
                                d_k <= d_k + 1;
                            end if;
                        end if;

                    -- kart yazarken DAT0 = 0 (mesgul); 1 olunca bitti
                    when D_WBUSY =>
                        if fall = '1' then
                            if dat_s2(0) = '1' and d_tmo > 4 then
                                d_ok    <= '1';
                                d_state <= D_DONE;
                            elsif d_tmo = 8_000_000 then
                                d_state <= D_DONE;      -- ~320 ms
                            else
                                d_tmo <= d_tmo + 1;
                            end if;
                        end if;

                    -- okuma: kartin baslangic bitini bekle (en fazla ~320 ms)
                    when D_RWAIT =>
                        if fall = '1' then
                            if dat_s2(0) = '0' then
                                d_state <= D_RDATA;
                            elsif d_tmo = 8_000_000 then
                                d_state <= D_DONE;      -- d_ok = 0
                            else
                                d_tmo <= d_tmo + 1;
                            end if;
                        end if;

                    -- 1024 nibble: ilk 96 nibble (48 bayt) rd_buf'a
                    when D_RDATA =>
                        if fall = '1' then
                            nib := dat_s2;
                            if d_n < 96 then
                                rd_buf <= rd_buf(379 downto 0) & nib;
                            end if;
                            for i in 0 to 3 loop
                                c(i) := crc16(crc(i), nib(i));
                            end loop;
                            crc <= c;
                            if d_n = 1023 then
                                d_k     <= 0;
                                d_state <= D_RCRC;
                            else
                                d_n <= d_n + 1;
                            end if;
                        end if;

                    -- 16 CRC biti karsilastir, sonra bitis biti
                    when D_RCRC =>
                        if fall = '1' then
                            if d_k = 16 then
                                d_ok    <= not d_rerr;
                                d_state <= D_DONE;
                            else
                                e := '0';
                                for i in 0 to 3 loop
                                    if dat_s2(i) /= crc(i)(15) then
                                        e := '1';
                                    end if;
                                    c(i) := crc(i)(14 downto 0) & '0';
                                end loop;
                                crc <= c;
                                if e = '1' then
                                    d_rerr <= '1';
                                end if;
                                d_k <= d_k + 1;
                            end if;
                        end if;

                    when D_DONE =>
                        d_busy  <= '0';
                        d_state <= D_IDLE;

                end case;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- baslatma, ayar okuma, tarama ve kayit
    ----------------------------------------------------------------
    init : process(clk)

        -- komut ver (bir sonraki clk'de motor baslar)
        procedure send(idx : integer;
                       arg : std_logic_vector(31 downto 0);
                       rl  : integer) is
        begin
            c_frame <= frame(idx, arg);
            c_rlen  <= rl;
            c_go    <= '1';
        end procedure;

        -- tek blok oku: CMD17 ve veri motoru birlikte baslar
        -- (veri cevaptan hemen sonra gelebilir)
        procedure read_blk(s : unsigned(31 downto 0)) is
        begin
            send(17, std_logic_vector(s), 48);
            d_wr <= '0';
            d_go <= '1';
        end procedure;

        -- blok yaz (CMD25 acikken). lim: FIFO'dan alinacak en fazla
        -- kelime (son blokta kapatma anindaki miktar, gerisi FF)
        procedure write_blk(kind : std_logic_vector(1 downto 0);
                            lim  : integer) is
        begin
            d_wr   <= '1';
            d_meta <= kind;
            d_lim  <= lim;
            d_go   <= '1';
        end procedure;

        variable r  : std_logic_vector(47 downto 0);
        variable ss : unsigned(31 downto 0);

    begin
        if rising_edge(clk) then
            rst_s  <= rst_s(0) & reset_n;
            mode_s <= mode_s(0) & sd_mode;
            new_s  <= new_s(1 downto 0) & rec_new_t;
            c_go   <= '0';
            d_go   <= '0';
            -- 48 bitlik cevap c_resp'in alt bitlerinde
            r := c_resp(47 downto 0);

            -- yeni ayar geldi (toggle): kayit aciksa kapatilacak
            if new_s(2) /= new_s(1) then
                new_req <= '1';
            end if;

            if run = '0' then
                i_state  <= I_PWR;
                i_wait   <= 0;
                i_tries  <= 0;
                div_max  <= DIV_ID;
                s_err    <= (others => '0');
                s_cfg_ok <= '0';
                full     <= '0';
                new_req  <= '0';
            else
                case i_state is

                    -- guc geldikten sonra bekle
                    when I_PWR =>
                        if i_wait = WAIT_PWR then
                            i_wait  <= 0;
                            i_state <= I_CLK74;
                        else
                            i_wait <= i_wait + 1;
                        end if;

                    -- CMD=1 iken en az 74 saat (80 sayiyoruz)
                    when I_CLK74 =>
                        if rise = '1' then
                            if i_wait = 80 then
                                i_wait  <= 0;
                                send(0, x"00000000", 0);
                                i_state <= I_CMD0;
                            else
                                i_wait <= i_wait + 1;
                            end if;
                        end if;

                    -- CMD0 bitti -> CMD8 (voltaj 2.7-3.6 V, desen AA)
                    when I_CMD0 =>
                        if c_busy = '0' and c_go = '0' then
                            send(8, x"000001AA", 48);
                            i_state <= I_CMD8;
                        end if;

                    -- R7: arg alaninin alt 12 biti 1AA donmeli
                    when I_CMD8 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' and r(19 downto 8) = x"1AA" then
                                send(55, x"00000000", 48);
                                i_state <= I_CMD55;
                            else
                                s_err   <= x"1";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    when I_CMD55 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                -- HCS=1, 3.2-3.4 V
                                send(41, x"40300000", 48);
                                i_state <= I_ACMD41;
                            else
                                s_err   <= x"2";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- R3: OCR bit31 = 1 -> kart hazir (yoksa tekrar)
                    when I_ACMD41 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '0' then
                                s_err   <= x"3";
                                i_state <= I_ERR;
                            elsif r(39) = '1' then
                                send(2, x"00000000", 136);
                                i_state <= I_CMD2;
                            elsif i_tries = 4000 then
                                s_err   <= x"4";
                                i_state <= I_ERR;
                            else
                                i_tries <= i_tries + 1;
                                send(55, x"00000000", 48);
                                i_state <= I_CMD55;
                            end if;
                        end if;

                    when I_CMD2 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                send(3, x"00000000", 48);
                                i_state <= I_CMD3;
                            else
                                s_err   <= x"5";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- R6: RCA = arg alaninin ust 16 biti
                    when I_CMD3 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                s_rca   <= r(39 downto 24);
                                div_max <= DIV_TX;
                                i_state <= I_FAST;
                            else
                                s_err   <= x"6";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- saat hizlandi, birkac saat bekleyip CMD7
                    when I_FAST =>
                        if rise = '1' then
                            if i_wait = 8 then
                                i_wait  <= 0;
                                send(7, s_rca & x"0000", 48);
                                i_state <= I_CMD7;
                            else
                                i_wait <= i_wait + 1;
                            end if;
                        end if;

                    when I_CMD7 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                i_state <= I_BUSY;
                            else
                                s_err   <= x"7";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- R1b: kart DAT0'i dusuk tutarken mesgul
                    when I_BUSY =>
                        if rise = '1' and dat_s2(0) = '1' then
                            send(55, s_rca & x"0000", 48);
                            i_state <= I_CMD55B;
                        end if;

                    when I_CMD55B =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                -- 2 = 4-bit veri yolu
                                send(6, x"00000002", 48);
                                i_state <= I_ACMD6;
                            else
                                s_err   <= x"8";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- 4-bit hazir: ayar sektorunu oku
                    when I_ACMD6 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                read_blk(to_unsigned(CFG_SECTOR, 32));
                                i_state <= I_CFG_C;
                            else
                                s_err   <= x"9";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    when I_CFG_C =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                i_state <= I_CFG_D;
                            else
                                s_err   <= x"A";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- "CKRADAR1" varsa ayar gecerli -> segmentleri tara.
                    -- Yoksa kart hazirlanmamis: kayit yok (READY'de bekle)
                    when I_CFG_D =>
                        if d_busy = '0' and d_go = '0' then
                            if d_ok = '1'
                               and rd_buf(383 downto 320) = MAGIC_CFG then
                                s_cfg_ok <= '1';
                                s_pkt    <= rd_buf(319 downto 128);
                                s_flags  <= rd_buf(127 downto 120);
                                card_id  <= rd32(rd_buf, 36);
                                max_seg  <= unsigned(rd32(rd_buf, 40));
                                seg_k    <= (others => '0');
                                sess     <= (others => '0');
                                i_state  <= I_SCAN;
                            elsif d_ok = '1' then
                                i_state  <= I_READY;
                            else
                                s_err    <= x"B";
                                i_state  <= I_ERR;
                            end if;
                        end if;

                    -- segment basliklarini sirayla oku (sess = gorulen
                    -- en buyuk oturum). Bos/eski bulunca dur.
                    when I_SCAN =>
                        if seg_k >= max_seg then
                            full    <= '1';
                            i_state <= I_READY;
                        else
                            ss := to_unsigned(REC_SECTOR, 32)
                                  + resize(seg_k * to_unsigned(SEG_BLOCKS, 17), 32);
                            read_blk(ss);
                            i_state <= I_SCAN_C;
                        end if;

                    when I_SCAN_C =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                i_state <= I_SCAN_D;
                            else
                                s_err   <= x"A";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    when I_SCAN_D =>
                        if d_busy = '0' and d_go = '0' then
                            if d_ok = '1'
                               and (rd_buf(383 downto 320) = MAGIC_SEG
                                    or rd_buf(383 downto 320) = MAGIC_END)
                               and rd32(rd_buf, 8) = card_id
                               and unsigned(rd32(rd_buf, 12)) >= sess then
                                -- dolu segment: devam
                                sess    <= unsigned(rd32(rd_buf, 12));
                                seg_k   <= seg_k + 1;
                                i_state <= I_SCAN;
                            elsif d_ok = '1' then
                                -- ilk bos segment: yeni oturum buradan
                                sess    <= sess + 1;
                                rec_no  <= (others => '0');
                                i_state <= I_READY;
                            else
                                s_err   <= x"B";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- hazir: izin varken FIFO'da bir blok birikince yeni
                    -- kayit (yeni segmentin basindan, CMD25)
                    when I_READY =>
                        new_req <= '0';
                        if rec_ok = '1' and unsigned(f_cnt) >= 128 then
                            ss := to_unsigned(REC_SECTOR, 32)
                                  + resize(seg_k * to_unsigned(SEG_BLOCKS, 17), 32);
                            sector   <= ss;
                            seg_no   <= (others => '0');
                            data_blk <= (others => '0');
                            in_seg   <= 0;
                            hdr_pkt  <= cfg_used;
                            hdr_mode <= mode_s(1);
                            send(25, std_logic_vector(ss), 48);
                            i_state  <= I_W_CMD25;
                        end if;

                    when I_W_CMD25 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                write_blk("01", 0);   -- segment basligi
                                i_state <= I_W_HDR;
                            else
                                s_err   <= x"C";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- siradaki blok: segment dolduysa yeni baslik; veri
                    -- varsa yaz; kapatma gerekiyorsa kalan veri + END.
                    -- (once FIFO'daki tam bloklar yazilir, sonra kapanir)
                    when I_W_NEXT =>
                        if in_seg = SEG_BLOCKS then
                            if seg_k + 1 >= max_seg then
                                -- kart doldu: END'e yer yok, kapat
                                full <= '1';
                                send(12, x"00000000", 48);
                                i_state <= I_W_CMD12;
                            else
                                seg_k  <= seg_k + 1;
                                seg_no <= seg_no + 1;
                                in_seg <= 0;
                                write_blk("01", 0);
                                i_state <= I_W_HDR;
                            end if;
                        elsif unsigned(f_cnt) >= 128 then
                            idle <= 0;
                            write_blk("00", 128);
                            i_state <= I_W_BLK;
                        elsif new_req = '1' or rec_ok = '0'
                              or idle = IDLE_END then
                            if f_empty = '0' then
                                -- FF dolgulu son blok: yalnizca simdi
                                -- FIFO'da olanlar (yeni akis girmesin)
                                write_blk("00", to_integer(unsigned(f_cnt)));
                                i_state <= I_W_LAST;
                            else
                                write_blk("10", 0);
                                i_state <= I_W_END;
                            end if;
                        else
                            idle <= idle + 1;
                        end if;

                    -- blok yazildi: kart 010 (kabul) demeli
                    when I_W_HDR | I_W_BLK | I_W_LAST | I_W_END =>
                        if d_busy = '0' and d_go = '0' then
                            if d_ok = '1' and d_stat = "010" then
                                sector <= sector + 1;
                                s_blk  <= s_blk + 1;
                                in_seg <= in_seg + 1;
                                if i_state = I_W_BLK
                                   or i_state = I_W_LAST then
                                    data_blk <= data_blk + 1;
                                end if;
                                if i_state = I_W_LAST then
                                    if in_seg + 1 < SEG_BLOCKS then
                                        write_blk("10", 0);
                                        i_state <= I_W_END;
                                    elsif seg_k + 1 < max_seg then
                                        -- END yeni segmentin basina
                                        seg_k  <= seg_k + 1;
                                        in_seg <= 0;
                                        write_blk("10", 0);
                                        i_state <= I_W_END;
                                    else
                                        full <= '1';
                                        send(12, x"00000000", 48);
                                        i_state <= I_W_CMD12;
                                    end if;
                                elsif i_state = I_W_END then
                                    send(12, x"00000000", 48);
                                    i_state <= I_W_CMD12;
                                else
                                    idle    <= 0;
                                    i_state <= I_W_NEXT;
                                end if;
                            else
                                s_err   <= x"D";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- CMD12: kaydi kapat (R1b: DAT0 mesgul bitene kadar)
                    when I_W_CMD12 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                i_state <= I_W_BUSY;
                            else
                                s_err   <= x"E";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- sonraki kayit yeni segmentten
                    when I_W_BUSY =>
                        if rise = '1' and dat_s2(0) = '1' then
                            seg_k  <= seg_k + 1;
                            rec_no <= rec_no + 1;
                            if seg_k + 1 >= max_seg then
                                full <= '1';
                            end if;
                            i_state <= I_READY;
                        end if;

                    when I_ERR =>
                        null;

                end case;
            end if;
        end if;
    end process;

end rtl;
