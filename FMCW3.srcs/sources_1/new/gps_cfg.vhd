--------------------------------------------------------------------
-- gps_cfg: acilista GPS'e ayar paketi gonderir (UART TX)
--
-- Tek bir UBX-CFG-VALSET paketi (RAM katmani), SAR icin:
--   UBX NAV-PVT acik (UART1), NMEA GGA/GLL/GSA/GSV/RMC/VTG kapali
--   CFG-RATE-MEAS      100 ms  -> 10 Hz
--   CFG-NAVSPG-DYNMODEL 4      -> otomotiv (drone icin 6)
--   CFG-TP-PERIOD(_LOCK) 1 s, CFG-TP-LEN_LOCK 100 ms -> PPS 1 Hz
--   CFG-UART1-BAUDRATE 115200
--
-- GPS hangi hizda olursa olsun tutsun diye paket uc hizda
-- gonderilir: 9600, 38400, 115200. Sonra hat bosta (1) kalir.
--------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gps_cfg is
    generic (
        CLK_HZ   : integer := 40_000_000;
        START_MS : integer := 1500;   -- GPS'in acilmasini bekle
        GAP_MS   : integer := 100     -- hizlar arasi bekleme
    );
    port (
        clk      : in  std_logic;
        reset_n  : in  std_logic;
        gps_tx   : out std_logic;     -- FPGA -> GPS RX
        cfg_done : out std_logic      -- uc gonderim bitti
    );
end gps_cfg;

architecture rtl of gps_cfg is

    -- UBX-CFG-VALSET, 90 bayt (B5 62 ... checksum)
    type rom_t is array (0 to 89) of std_logic_vector(7 downto 0);
    constant ROM : rom_t := (
        x"B5", x"62", x"06", x"8A", x"52", x"00", x"00", x"01",
        x"00", x"00", x"07", x"00", x"91", x"20", x"01", x"BB",
        x"00", x"91", x"20", x"00", x"CA", x"00", x"91", x"20",
        x"00", x"C0", x"00", x"91", x"20", x"00", x"C5", x"00",
        x"91", x"20", x"00", x"AC", x"00", x"91", x"20", x"00",
        x"B1", x"00", x"91", x"20", x"00", x"01", x"00", x"21",
        x"30", x"64", x"00", x"21", x"00", x"11", x"20", x"04",
        x"02", x"00", x"05", x"40", x"40", x"42", x"0F", x"00",
        x"03", x"00", x"05", x"40", x"40", x"42", x"0F", x"00",
        x"05", x"00", x"05", x"40", x"A0", x"86", x"01", x"00",
        x"01", x"00", x"52", x"40", x"00", x"C2", x"01", x"00",
        x"AD", x"A5"
    );

    -- her hiz icin bit suresi (saat)
    type int3_t is array (0 to 2) of integer;
    constant BIT_CLKS : int3_t := (
        CLK_HZ / 9600, CLK_HZ / 38400, CLK_HZ / 115200);

    constant START_CLKS : integer := START_MS * (CLK_HZ / 1000);
    constant GAP_CLKS   : integer := GAP_MS * (CLK_HZ / 1000);

    type state_t is (S_WAIT, S_BYTE, S_BITS, S_GAP, S_DONE);
    signal state : state_t := S_WAIT;
    signal cnt   : integer range 0 to START_CLKS + GAP_CLKS := 0;
    signal pass  : integer range 0 to 2 := 0;
    signal idx   : integer range 0 to 89 := 0;
    signal bitn  : integer range 0 to 9 := 0;
    signal sh    : std_logic_vector(8 downto 0) := (others => '1');

begin

    cfg_done <= '1' when state = S_DONE else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if reset_n = '0' then
                state  <= S_WAIT;
                cnt    <= START_CLKS;
                pass   <= 0;
                gps_tx <= '1';
            else
                case state is

                    -- acilista bekle
                    when S_WAIT =>
                        if cnt = 0 then
                            idx   <= 0;
                            state <= S_BYTE;
                        else
                            cnt <= cnt - 1;
                        end if;

                    -- start biti + bayti yukle
                    when S_BYTE =>
                        gps_tx <= '0';
                        sh     <= '1' & ROM(idx);
                        bitn   <= 0;
                        cnt    <= BIT_CLKS(pass) - 1;
                        state  <= S_BITS;

                    -- 8 veri biti (LSB once) + stop biti
                    when S_BITS =>
                        if cnt = 0 then
                            if bitn = 9 then
                                if idx = 89 then
                                    cnt   <= GAP_CLKS;
                                    state <= S_GAP;
                                else
                                    idx   <= idx + 1;
                                    state <= S_BYTE;
                                end if;
                            else
                                gps_tx <= sh(0);
                                sh     <= '1' & sh(8 downto 1);
                                bitn   <= bitn + 1;
                                cnt    <= BIT_CLKS(pass) - 1;
                            end if;
                        else
                            cnt <= cnt - 1;
                        end if;

                    -- sonraki hiza gec
                    when S_GAP =>
                        if cnt = 0 then
                            if pass = 2 then
                                state <= S_DONE;
                            else
                                pass  <= pass + 1;
                                idx   <= 0;
                                state <= S_BYTE;
                            end if;
                        else
                            cnt <= cnt - 1;
                        end if;

                    when S_DONE =>
                        gps_tx <= '1';

                end case;
            end if;
        end if;
    end process;

end rtl;
