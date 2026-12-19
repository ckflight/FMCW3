----------------------------------------------------------------------------------
-- sd_card.vhd : SD kart (SD modu, 4-bit) - ADIM SD-1: sadece baslatma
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
        WAIT_PWR  : integer := 100_000   -- 1 ms acilis beklemesi (clk)
    );
    port (
        clk       : in    std_logic;     -- 100 MHz
        reset_n   : in    std_logic;
        sd_clk    : out   std_logic;
        sd_cmd    : inout std_logic;
        sd_dat    : inout std_logic_vector(3 downto 0);
        init_done : out   std_logic;     -- 1: kart hazir (4-bit, 25 MHz)
        init_err  : out   std_logic;     -- 1: baslatma basarisiz
        err_step  : out   std_logic_vector(3 downto 0); -- hata adimi
        rca       : out   std_logic_vector(15 downto 0);
        dbg_state : out   std_logic_vector(3 downto 0)  -- ILA icin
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
    signal dat0_s   : std_logic_vector(1 downto 0) := "11";

    -- baslatma adimlari
    type i_state_t is (I_PWR, I_CLK74, I_CMD0, I_CMD8, I_CMD55, I_ACMD41,
                       I_CMD2, I_CMD3, I_FAST, I_CMD7, I_BUSY,
                       I_CMD55B, I_ACMD6, I_DONE, I_ERR);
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

begin

    sd_clk  <= clk_q;
    sd_cmd  <= cmd_out when cmd_oe = '1' else 'Z';
    -- SD-1'de DAT hatlari surulmez (DAT3 dusuk olursa kart SPI'ye gecer)
    sd_dat  <= (others => 'Z');
    rca       <= s_rca;
    err_step  <= s_err;
    init_done <= '1' when i_state = I_DONE else '0';
    init_err  <= '1' when i_state = I_ERR  else '0';
    -- adim numarasi: I_PWR=0, I_CLK74=1 ... I_DONE=13, I_ERR=14
    dbg_state <= std_logic_vector(
                     to_unsigned(i_state_t'pos(i_state), 4));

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
            dat0_s <= dat0_s(0) & to_x01(sd_dat(0));

            if rst_s(1) = '0' then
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
            -- 48 bitlik cevap c_resp'in alt bitlerinde
            r := c_resp(47 downto 0);

            if rst_s(1) = '0' then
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
                        if rise = '1' and dat0_s(1) = '1' then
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
                                i_state <= I_DONE;
                            else
                                s_err   <= x"9";
                                i_state <= I_ERR;
                            end if;
                        end if;

                    when I_DONE | I_ERR =>
                        null;

                end case;
            end if;
        end if;
    end process;

end rtl;
