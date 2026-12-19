----------------------------------------------------------------------------------
-- sd_card.vhd : SD kart (SD modu, 4-bit)
--   SD-1: baslatma
--   SD-2: test - TEST_SECTOR'e bilinen desen yaz (CMD24), geri oku (CMD17),
--         karsilastir -> test_done / test_ok / err_cnt
--   Kart cikarilinca (card_det = 1) her sey sifirlanir, takilinca bastan.
--
-- Acilista karti tanir ve veri yazmaya hazir hale getirir:
--   74+ saat (CMD=1)  -> CMD0  kart bosta
--   CMD8  0x1AA       -> v2 kart mi (SDHC/SDXC sart)
--   CMD55 + ACMD41    -> kart hazir olana kadar tekrar (HCS=1)
--   CMD2              -> CID (icerigi kullanilmiyor)
--   CMD3              -> RCA (kartin adresi)
--   saat 400 kHz -> 25 MHz
--   CMD7  RCA         -> karti sec (R1b: DAT0 mesgul bitene kadar bekle)
--   CMD55 + ACMD6 2   -> 4-bit veri yolu
--   -> init_done = 1
--
-- Saat: clk = 100 MHz. SD_CLK bundan bolunur:
--   tanima 100M / DIV_ID (250 -> 400 kHz), veri 100M / DIV_TX (4 -> 25 MHz)
-- Host CMD'yi SD_CLK dusen kenarinda degistirir, kart yukselen kenarda okur.
-- Cevap da yukselen kenarda okunur. Cevap CRC'si kontrol edilmiyor (sade).
----------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sd_card is
    generic (
        DIV_ID    : integer := 250;      -- 400 kHz (tanima)
        DIV_TX    : integer := 4;        -- 25 MHz (veri)
        WAIT_PWR  : integer := 25_000_000; -- kart takilinca 250 ms bekle
        TEST_SECTOR : integer := 100       -- SD-2 test sektoru
    );
    port (
        clk       : in    std_logic;     -- 100 MHz
        reset_n   : in    std_logic;
        card_det  : in    std_logic;     -- 0: kart takili, 1: yok
        sd_clk    : out   std_logic;
        sd_cmd    : inout std_logic;
        sd_dat    : inout std_logic_vector(3 downto 0);
        init_done : out   std_logic;     -- 1: kart hazir (4-bit, 25 MHz)
        init_err  : out   std_logic;     -- 1: baslatma basarisiz
        err_step  : out   std_logic_vector(3 downto 0); -- hata adimi
        rca       : out   std_logic_vector(15 downto 0);
        test_done : out   std_logic;     -- SD-2: yaz + oku bitti
        test_ok   : out   std_logic;     -- 1: okunan = yazilan
        err_cnt   : out   std_logic_vector(15 downto 0); -- farkli nibble
        crc_stat  : out   std_logic_vector(2 downto 0);  -- 010 = kabul
        dbg_state : out   std_logic_vector(4 downto 0)  -- ILA icin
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

    -- veri hatti (DAT0..3) motoru: 512 baytlik tek blok yaz / oku
    type d_state_t is (D_IDLE, D_WSTART, D_WDATA, D_WCRC, D_WEND, D_WREL,
                       D_WSTAT, D_WSBITS, D_WBUSY, D_RWAIT, D_RDATA,
                       D_RCRC, D_DONE);
    signal d_state  : d_state_t := D_IDLE;
    signal d_go     : std_logic := '0';
    signal d_wr     : std_logic := '0';   -- 1: yaz, 0: oku
    signal d_busy   : std_logic := '0';
    signal d_ok     : std_logic := '0';   -- zaman asimi yok
    signal d_n      : integer range 0 to 1023 := 0;   -- nibble sirasi
    signal d_k      : integer range 0 to 16 := 0;
    signal d_tmo    : integer range 0 to 8_000_000 := 0;
    signal d_errs   : unsigned(15 downto 0) := (others => '0');
    signal d_stat   : std_logic_vector(2 downto 0) := "000";
    signal dat_oe   : std_logic := '0';
    signal dat_out  : std_logic_vector(3 downto 0) := "1111";
    type crc4_t is array (0 to 3) of std_logic_vector(15 downto 0);
    signal crc      : crc4_t := (others => (others => '0'));

    -- baslatma adimlari
    type i_state_t is (I_PWR, I_CLK74, I_CMD0, I_CMD8, I_CMD55, I_ACMD41,
                       I_CMD2, I_CMD3, I_FAST, I_CMD7, I_BUSY,
                       I_CMD55B, I_ACMD6, I_DONE, I_ERR,
                       -- SD-2 test
                       I_T_CMD24, I_T_WR, I_T_CMD17, I_T_RD, I_T_DONE);
    signal i_state  : i_state_t := I_PWR;
    signal i_wait   : integer range 0 to 100_000_000 := 0;
    signal i_tries  : integer range 0 to 4095 := 0;
    signal s_rca    : std_logic_vector(15 downto 0) := (others => '0');
    signal s_err    : std_logic_vector(3 downto 0) := (others => '0');
    signal rst_s    : std_logic_vector(1 downto 0) := "00";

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

    -- test deseni: n. nibble (bayt b = n/2, ust nibble once).
    -- bayt = b'nin alt 8 biti; ikinci 256 baytta ters (adres hatasi yakalar)
    function pat(n : integer) return std_logic_vector is
        variable b : unsigned(8 downto 0);
        variable v : std_logic_vector(7 downto 0);
    begin
        b := to_unsigned(n / 2, 9);
        v := std_logic_vector(b(7 downto 0));
        if b(8) = '1' then
            v := not v;
        end if;
        if n mod 2 = 0 then
            return v(7 downto 4);
        else
            return v(3 downto 0);
        end if;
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

begin

    sd_clk  <= clk_q;
    sd_cmd  <= cmd_out when cmd_oe = '1' else 'Z';
    -- DAT sadece yazarken surulur (bosta pull-up ile 1)
    sd_dat  <= dat_out when dat_oe = '1' else (others => 'Z');
    test_done <= '1' when i_state = I_T_DONE else '0';
    test_ok   <= '1' when i_state = I_T_DONE and d_errs = 0
                          and d_stat = "010" else '0';
    err_cnt   <= std_logic_vector(d_errs);
    crc_stat  <= d_stat;
    rca       <= s_rca;
    err_step  <= s_err;
    -- baslatma bitti (test adimlarinda da 1 kalir)
    init_done <= '1' when i_state = I_DONE
                     or i_state_t'pos(i_state) >= i_state_t'pos(I_T_CMD24)
                     else '0';
    init_err  <= '1' when i_state = I_ERR  else '0';
    -- adim numarasi (hex): I_PWR=00 ... I_DONE=0D, I_ERR=0E, I_T_CMD24=0F,
    -- I_T_WR=10, I_T_CMD17=11, I_T_RD=12, I_T_DONE=13
    dbg_state <= std_logic_vector(
                     to_unsigned(i_state_t'pos(i_state), 5));
    -- kart takili (cd=0) ve reset yoksa calis
    run <= rst_s(1) and not cd_s(1);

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

                    -- cevabin baslangic biti (0) icin en fazla 255 saat.
                    -- Okuma dusen kenar aninda: cmd_s(1) 2 clk (20 ns)
                    -- onceki degeri, yani SD_CLK yukselen kenarindaki
                    -- degeri verir (25 MHz'te de bitin ortasi)
                    when C_WAIT =>
                        if fall = '1' then
                            if cmd_s(1) = '0' then
                                -- baslangic biti 0 (c_resp(0))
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
    -- veri motoru: d_go ile 512 baytlik bir blok yazar (d_wr=1) ya da
    -- okuyup desenle karsilastirir (d_wr=0). Her nibble DAT3..0'da:
    -- DAT3 = bit7/bit3 ... DAT0 = bit4/bit0. Her hattin kendi CRC16'si var.
    -- Yazma: dusen kenarda surer. Okuma: komut motoru gibi dusen kenar
    -- aninda dat_s2 (= yukselen kenardaki deger) okunur.
    ----------------------------------------------------------------
    dateng : process(clk)
        variable nib : std_logic_vector(3 downto 0);
        variable c   : crc4_t;
    begin
        if rising_edge(clk) then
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
                            d_n    <= 0;
                            d_k    <= 0;
                            d_tmo  <= 0;
                            crc    <= (others => (others => '0'));
                            if d_wr = '1' then
                                d_state <= D_WSTART;
                            else
                                d_errs  <= (others => '0');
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

                    -- 1024 nibble = 512 bayt, CRC'ler ayni anda
                    when D_WDATA =>
                        if fall = '1' then
                            nib := pat(d_n);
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

                    -- kart yazarken DAT0 = 0 (mesgul); 1 olunca bitti.
                    -- (bitis biti + bir kac saat sonra mesgul baslar)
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

                    -- 1024 nibble oku, beklenen desenle karsilastir
                    when D_RDATA =>
                        if fall = '1' then
                            if dat_s2 /= pat(d_n) then
                                d_errs <= d_errs + 1;
                            end if;
                            if d_n = 1023 then
                                d_k     <= 0;
                                d_state <= D_RCRC;
                            else
                                d_n <= d_n + 1;
                            end if;
                        end if;

                    -- 16 CRC biti + bitis biti (kontrol edilmiyor)
                    when D_RCRC =>
                        if fall = '1' then
                            if d_k = 16 then
                                d_ok    <= '1';
                                d_state <= D_DONE;
                            else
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
    -- baslatma sirasi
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

        variable r : std_logic_vector(47 downto 0);

    begin
        if rising_edge(clk) then
            rst_s <= rst_s(0) & reset_n;
            c_go  <= '0';
            d_go  <= '0';
            -- 48 bitlik cevap c_resp'in alt bitlerinde
            r := c_resp(47 downto 0);

            if run = '0' then
                i_state <= I_PWR;
                i_wait  <= 0;
                i_tries <= 0;
                div_max <= DIV_ID;
                s_err   <= (others => '0');
            else
                case i_state is

                    -- guc geldikten sonra 1 ms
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

                    when I_ACMD6 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                -- SD-2: test sektorune yaz (SDHC: arg =
                                -- sektor numarasi)
                                send(24, std_logic_vector(
                                     to_unsigned(TEST_SECTOR, 32)), 48);
                                i_state <= I_T_CMD24;
                            else
                                s_err   <= x"9";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- CMD24 cevabi geldi -> 512 bayt deseni yaz
                    when I_T_CMD24 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                d_wr    <= '1';
                                d_go    <= '1';
                                i_state <= I_T_WR;
                            else
                                s_err   <= x"A";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- yazma bitti: kart 010 (kabul) demeli; sonra oku.
                    -- Veri cevaptan hemen sonra gelebilir: okuma motoru
                    -- komutla ayni anda baslar
                    when I_T_WR =>
                        if d_busy = '0' and d_go = '0' then
                            if d_ok = '1' and d_stat = "010" then
                                send(17, std_logic_vector(
                                     to_unsigned(TEST_SECTOR, 32)), 48);
                                d_wr    <= '0';
                                d_go    <= '1';
                                i_state <= I_T_CMD17;
                            else
                                s_err   <= x"B";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    when I_T_CMD17 =>
                        if c_busy = '0' and c_go = '0' then
                            if c_ok = '1' then
                                i_state <= I_T_RD;
                            else
                                s_err   <= x"C";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    -- okuma bitti (d_errs = farkli nibble sayisi)
                    when I_T_RD =>
                        if d_busy = '0' and d_go = '0' then
                            if d_ok = '1' then
                                i_state <= I_T_DONE;
                            else
                                s_err   <= x"D";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    when I_DONE | I_ERR | I_T_DONE =>
                        null;

                end case;
            end if;
        end if;
    end process;

end rtl;
