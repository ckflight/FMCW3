--------------------------------------------------------------------
-- xadc_port: FPGA ic sicakligi ve besleme gerilimleri (XADC)
--
-- XADC surekli tarama modunda kendi kendine olcer (16 ornek
-- ortalama): sicaklik, VCCINT, VCCAUX, VCCBRAM. Bu modul saniyede
-- RATE_HZ kez DRP'den dort sonucu okur ve sensor paketi yapar.
--
-- Paket (tip 4, 6 kelime):
--   kelime 0 : CACACACA
--   kelime 1 : 04 | 00 | 00 | 08 (8 bayt veri)
--   kelime 2 : zaman ust 32 bit (olcumun okundugu an)
--   kelime 3 : zaman alt 32 bit
--   kelime 4 : sicaklik (31..16) | VCCINT  (15..0)
--   kelime 5 : VCCAUX   (31..16) | VCCBRAM (15..0)
-- Her deger XADC'nin 16 bitlik sonucu, olcum ust 12 bitte:
--   sicaklik C = (d >> 4) * 503.975 / 4096 - 273.15
--   gerilim  V = (d >> 4) * 3 / 4096
--------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity xadc_port is
    generic (
        CLK_HZ  : integer := 40_000_000;
        RATE_HZ : integer := 1
    );
    port (
        clk       : in  std_logic;
        reset_n   : in  std_logic;
        timebase  : in  std_logic_vector(63 downto 0);

        -- sensor paketi arayuzu (gps_port / imu_port ile ayni)
        pkt_avail : out std_logic;
        pkt_len   : out std_logic_vector(4 downto 0);
        pkt_addr  : in  std_logic_vector(3 downto 0);
        pkt_word  : out std_logic_vector(31 downto 0);
        pkt_done  : in  std_logic
    );
end xadc_port;

architecture rtl of xadc_port is

    -- Xilinx XADC primitifi (Vivado kendi primitifine baglar,
    -- simulasyonda testbench'teki model kullanilir)
    component XADC is
        generic (
            INIT_40 : bit_vector(15 downto 0) := x"0000";
            INIT_41 : bit_vector(15 downto 0) := x"0000";
            INIT_42 : bit_vector(15 downto 0) := x"0800";
            INIT_48 : bit_vector(15 downto 0) := x"0000";
            INIT_49 : bit_vector(15 downto 0) := x"0000";
            INIT_4A : bit_vector(15 downto 0) := x"0000";
            INIT_4B : bit_vector(15 downto 0) := x"0000"
        );
        port (
            DCLK      : in  std_ulogic;
            RESET     : in  std_ulogic;
            DADDR     : in  std_logic_vector(6 downto 0);
            DEN       : in  std_ulogic;
            DWE       : in  std_ulogic;
            DI        : in  std_logic_vector(15 downto 0);
            DO        : out std_logic_vector(15 downto 0);
            DRDY      : out std_ulogic;
            CONVST    : in  std_ulogic := '0';
            CONVSTCLK : in  std_ulogic := '0';
            VAUXP     : in  std_logic_vector(15 downto 0) := (others => '0');
            VAUXN     : in  std_logic_vector(15 downto 0) := (others => '0');
            ALM       : out std_logic_vector(7 downto 0);
            BUSY      : out std_ulogic;
            CHANNEL   : out std_logic_vector(4 downto 0);
            EOC       : out std_ulogic;
            EOS       : out std_ulogic;
            JTAGBUSY     : out std_ulogic;
            JTAGLOCKED   : out std_ulogic;
            JTAGMODIFIED : out std_ulogic;
            MUXADDR   : out std_logic_vector(4 downto 0);
            OT        : out std_ulogic
        );
    end component;

    constant MARK   : std_logic_vector(31 downto 0) := x"CACACACA";
    constant PERIOD : integer := CLK_HZ / RATE_HZ;

    -- okunacak DRP adresleri: sicaklik, VCCINT, VCCAUX, VCCBRAM
    type addr_t is array (0 to 3) of std_logic_vector(6 downto 0);
    constant ADDRS : addr_t := ("0000000", "0000001", "0000010",
                                "0000110");

    type word_t is array (0 to 5) of std_logic_vector(31 downto 0);
    signal pkt : word_t := (others => (others => '0'));

    type val_t is array (0 to 3) of std_logic_vector(15 downto 0);
    signal val : val_t := (others => (others => '0'));

    type state_t is (S_WAIT, S_REQ, S_RDY, S_READY);
    signal state : state_t := S_WAIT;
    signal tmr   : integer range 0 to PERIOD := 0;
    signal ch    : integer range 0 to 3 := 0;
    signal t_rd  : std_logic_vector(63 downto 0) := (others => '0');

    signal x_rst  : std_ulogic;
    signal daddr  : std_logic_vector(6 downto 0) := (others => '0');
    signal den    : std_ulogic := '0';
    signal dout   : std_logic_vector(15 downto 0);
    signal drdy   : std_ulogic;

begin

    x_rst <= not reset_n;

    -- surekli tarama, 16 ornek ortalama, ADC saati 40/4 = 10 MHz
    xadc_i : XADC
    generic map (
        INIT_40 => x"1000",   -- 16 ornek ortalama
        INIT_41 => x"2FFE",   -- surekli tarama, kalibrasyon acik,
                              --   alarmlar kapali (OT acik)
        INIT_42 => x"0400",   -- DCLK / 4
        INIT_48 => x"4701",   -- kal + sicaklik + VCCINT/AUX/BRAM
        INIT_49 => x"0000",   -- harici (VAUX) kanal yok
        INIT_4A => x"4700",   -- ayni kanallarda ortalama
        INIT_4B => x"0000"
    )
    port map (
        DCLK  => clk,
        RESET => x_rst,
        DADDR => daddr,
        DEN   => den,
        DWE   => '0',
        DI    => (others => '0'),
        DO    => dout,
        DRDY  => drdy,
        ALM   => open,
        BUSY  => open,
        CHANNEL => open,
        EOC   => open,
        EOS   => open,
        JTAGBUSY     => open,
        JTAGLOCKED   => open,
        JTAGMODIFIED => open,
        MUXADDR => open,
        OT    => open
    );

    pkt_avail <= '1' when state = S_READY else '0';
    pkt_len   <= "00110";
    pkt_word  <= pkt(to_integer(unsigned(pkt_addr)))
                 when unsigned(pkt_addr) < 6 else (others => '0');

    process(clk)
    begin
        if rising_edge(clk) then
            den <= '0';
            if reset_n = '0' then
                state <= S_WAIT;
                tmr   <= 0;
            else
                case state is

                    -- RATE_HZ'de bir oku
                    when S_WAIT =>
                        if tmr = PERIOD - 1 then
                            tmr   <= 0;
                            ch    <= 0;
                            t_rd  <= timebase;
                            state <= S_REQ;
                        else
                            tmr <= tmr + 1;
                        end if;

                    -- DRP okuma istegi (tek saatlik DEN)
                    when S_REQ =>
                        daddr <= ADDRS(ch);
                        den   <= '1';
                        state <= S_RDY;

                    when S_RDY =>
                        if drdy = '1' then
                            val(ch) <= dout;
                            if ch = 3 then
                                pkt(0) <= MARK;
                                pkt(1) <= x"04000008";
                                pkt(2) <= t_rd(63 downto 32);
                                pkt(3) <= t_rd(31 downto 0);
                                pkt(4) <= val(0) & val(1);
                                pkt(5) <= val(2) & dout;
                                state  <= S_READY;
                            else
                                ch    <= ch + 1;
                                state <= S_REQ;
                            end if;
                        end if;

                    -- control yazana kadar bekle (yazilmazsa sonraki
                    -- olcum bekler, sicaklik zaten yavas)
                    when S_READY =>
                        if pkt_done = '1' then
                            state <= S_WAIT;
                        end if;

                end case;
            end if;
        end if;
    end process;

end rtl;
