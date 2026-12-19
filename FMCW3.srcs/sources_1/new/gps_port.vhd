--------------------------------------------------------------------
-- gps_port: GPS UART alicisi + PPS zaman damgasi + sensor paketi
--
-- GPS'ten gelen byte'lar kucuk bir FIFO'da birikir. Paket hazir
-- olunca control.vhd onu chirp trailer'indan hemen sonra (gap
-- icinde) ADC FIFO'suna yazar. Paket formati (32 bit kelimeler):
--
--   kelime 0 : CACACACA                  isaretci
--   kelime 1 : tip(31..24) 0000 n(7..0)  tip 1 = PPS, 2 = GPS byte
--   kelime 2 : zaman ust 32 bit          PPS: kenar ani
--   kelime 3 : zaman alt 32 bit          GPS: paketin hazirlandigi an
--   kelime 4+: GPS byte'lari (ilk byte 31..24), en fazla 16 byte
--------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gps_port is
    generic (
        CLK_HZ : integer := 40_000_000;
        BAUD   : integer := 115_200
    );
    port (
        clk       : in  std_logic;
        reset_n   : in  std_logic;

        gps_rx    : in  std_logic;   -- GPS TX -> FPGA
        gps_pps   : in  std_logic;   -- GPS PPS (LED'den)

        timebase  : in  std_logic_vector(63 downto 0);

        -- control.vhd paket arayuzu
        pkt_avail : out std_logic;
        pkt_len   : out std_logic_vector(3 downto 0);
        pkt_addr  : in  std_logic_vector(2 downto 0);
        pkt_word  : out std_logic_vector(31 downto 0);
        pkt_done  : in  std_logic
    );
end gps_port;

architecture rtl of gps_port is

    constant BIT_CLKS  : integer := CLK_HZ / BAUD;
    constant MAX_BYTES : integer := 16;
    constant MARK      : std_logic_vector(31 downto 0) := x"CACACACA";

    -- giris senkronizasyonu (0 en yeni)
    signal rx_s  : std_logic_vector(2 downto 0) := "111";
    signal pps_s : std_logic_vector(2 downto 0) := "000";

    -- UART alici
    type rx_state_t is (RX_IDLE, RX_START, RX_DATA, RX_STOP);
    signal rx_state : rx_state_t := RX_IDLE;
    signal rx_cnt   : integer range 0 to BIT_CLKS := 0;
    signal rx_bit   : integer range 0 to 7 := 0;
    signal rx_sh    : std_logic_vector(7 downto 0) := (others => '0');
    signal rx_byte  : std_logic_vector(7 downto 0) := (others => '0');
    signal rx_valid : std_logic := '0';

    -- byte FIFO (256 x 8)
    type fifo_t is array (0 to 255) of std_logic_vector(7 downto 0);
    signal fifo   : fifo_t;
    signal wr_ptr : unsigned(7 downto 0) := (others => '0');
    signal rd_ptr : unsigned(7 downto 0) := (others => '0');
    signal count  : integer range 0 to 256 := 0;

    -- PPS
    signal pps_pend : std_logic := '0';
    signal pps_time : std_logic_vector(63 downto 0) := (others => '0');

    -- paket tamponu
    type pkt_t is array (0 to 7) of std_logic_vector(31 downto 0);
    signal pkt : pkt_t := (others => (others => '0'));

    type p_state_t is (P_IDLE, P_FILL, P_READY);
    signal p_state : p_state_t := P_IDLE;
    signal nbytes  : integer range 0 to MAX_BYTES := 0;
    signal k       : integer range 0 to MAX_BYTES := 0;
    signal len     : integer range 0 to 8 := 0;

begin

    pkt_avail <= '1' when p_state = P_READY else '0';
    pkt_len   <= std_logic_vector(to_unsigned(len, 4));
    pkt_word  <= pkt(to_integer(unsigned(pkt_addr)));

    ----------------------------------------------------------------
    -- UART alici: 8N1, bit ortasindan ornekler
    ----------------------------------------------------------------
    uart_rx : process(clk)
    begin
        if rising_edge(clk) then

            rx_s     <= rx_s(1 downto 0) & gps_rx;
            rx_valid <= '0';

            if reset_n = '0' then
                rx_state <= RX_IDLE;
            else
                case rx_state is

                    -- start biti bekle
                    when RX_IDLE =>
                        if rx_s(2) = '0' then
                            rx_cnt   <= BIT_CLKS / 2;
                            rx_state <= RX_START;
                        end if;

                    -- start bitinin ortasinda hala 0 mi
                    when RX_START =>
                        if rx_cnt = 0 then
                            if rx_s(2) = '0' then
                                rx_cnt   <= BIT_CLKS - 1;
                                rx_bit   <= 0;
                                rx_state <= RX_DATA;
                            else
                                rx_state <= RX_IDLE;
                            end if;
                        else
                            rx_cnt <= rx_cnt - 1;
                        end if;

                    -- 8 veri biti, LSB once
                    when RX_DATA =>
                        if rx_cnt = 0 then
                            rx_sh  <= rx_s(2) & rx_sh(7 downto 1);
                            rx_cnt <= BIT_CLKS - 1;
                            if rx_bit = 7 then
                                rx_state <= RX_STOP;
                            else
                                rx_bit <= rx_bit + 1;
                            end if;
                        else
                            rx_cnt <= rx_cnt - 1;
                        end if;

                    -- stop biti 1 ise byte gecerli
                    when RX_STOP =>
                        if rx_cnt = 0 then
                            if rx_s(2) = '1' then
                                rx_byte  <= rx_sh;
                                rx_valid <= '1';
                            end if;
                            rx_state <= RX_IDLE;
                        else
                            rx_cnt <= rx_cnt - 1;
                        end if;

                end case;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- FIFO + PPS + paket hazirlama
    ----------------------------------------------------------------
    packer : process(clk)
        variable pop : std_logic;
        variable n   : integer range 0 to MAX_BYTES;
        variable w   : integer range 0 to 7;
        variable b   : std_logic_vector(7 downto 0);
    begin
        if rising_edge(clk) then

            pps_s <= pps_s(1 downto 0) & gps_pps;

            if reset_n = '0' then
                wr_ptr   <= (others => '0');
                rd_ptr   <= (others => '0');
                count    <= 0;
                pps_pend <= '0';
                p_state  <= P_IDLE;
            else
                pop := '0';

                case p_state is

                    -- once PPS, yoksa bekleyen GPS byte'lari
                    when P_IDLE =>
                        if pps_pend = '1' then
                            pkt(0)   <= MARK;
                            pkt(1)   <= x"01000000";
                            pkt(2)   <= pps_time(63 downto 32);
                            pkt(3)   <= pps_time(31 downto 0);
                            len      <= 4;
                            pps_pend <= '0';
                            p_state  <= P_READY;

                        elsif count > 0 then
                            if count > MAX_BYTES then
                                n := MAX_BYTES;
                            else
                                n := count;
                            end if;
                            pkt(0) <= MARK;
                            pkt(1) <= x"020000"
                                      & std_logic_vector(to_unsigned(n, 8));
                            pkt(2) <= timebase(63 downto 32);
                            pkt(3) <= timebase(31 downto 0);
                            pkt(4) <= (others => '0');
                            pkt(5) <= (others => '0');
                            pkt(6) <= (others => '0');
                            pkt(7) <= (others => '0');
                            nbytes  <= n;
                            k       <= 0;
                            len     <= 4 + (n + 3) / 4;
                            p_state <= P_FILL;
                        end if;

                    -- her saatte bir byte'i yerine koy
                    when P_FILL =>
                        b := fifo(to_integer(rd_ptr));
                        w := 4 + k / 4;
                        case k mod 4 is
                            when 0      => pkt(w)(31 downto 24) <= b;
                            when 1      => pkt(w)(23 downto 16) <= b;
                            when 2      => pkt(w)(15 downto 8)  <= b;
                            when others => pkt(w)(7 downto 0)   <= b;
                        end case;
                        rd_ptr <= rd_ptr + 1;
                        pop    := '1';
                        if k = nbytes - 1 then
                            p_state <= P_READY;
                        else
                            k <= k + 1;
                        end if;

                    -- control.vhd yazinca bitti der
                    when P_READY =>
                        if pkt_done = '1' then
                            p_state <= P_IDLE;
                        end if;

                end case;

                -- PPS yukselen kenar: zamani yakala
                if pps_s(2) = '0' and pps_s(1) = '1' then
                    pps_pend <= '1';
                    pps_time <= timebase;
                end if;

                -- yeni byte FIFO'ya (doluysa atilir)
                if rx_valid = '1' and count < 256 then
                    fifo(to_integer(wr_ptr)) <= rx_byte;
                    wr_ptr <= wr_ptr + 1;
                    if pop = '0' then
                        count <= count + 1;
                    end if;
                elsif pop = '1' then
                    count <= count - 1;
                end if;

            end if;
        end if;
    end process;

end rtl;
