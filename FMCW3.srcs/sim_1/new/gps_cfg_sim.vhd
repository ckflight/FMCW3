-- gps_cfg_sim: GPS ayar paketinin uc hizda dogru gittigini kontrol
--
-- Sim hizli olsun diye CLK_HZ = 1 152 000 (bit basina 120/30/10 saat),
-- bekleme 1 ms. Testbench TX hattini ayni bit suresiyle cozer.
-- Beklenen (konsol), her hiz icin:
--   "hiz 0: 90 bayt, bas B5 62 06 8A, checksum AD A5"
--   "hiz 1: ..."  "hiz 2: ..."  sonra "gps_cfg_sim bitti, cfg_done=1"
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gps_cfg_sim is
end gps_cfg_sim;

architecture sim of gps_cfg_sim is

    constant CLK_HZ : integer := 1_152_000;
    type int3_t is array (0 to 2) of integer;
    constant BC : int3_t := (CLK_HZ / 9600, CLK_HZ / 38400,
                             CLK_HZ / 115200);

    signal clk     : std_logic := '0';
    signal reset_n : std_logic := '0';
    signal tx      : std_logic;
    signal done    : std_logic;

    function hx(v : std_logic_vector(7 downto 0)) return string is
        constant H : string(1 to 16) := "0123456789ABCDEF";
    begin
        return H(to_integer(unsigned(v(7 downto 4))) + 1)
             & H(to_integer(unsigned(v(3 downto 0))) + 1);
    end function;

begin

    clk <= not clk after 5 ns;

    dut : entity work.gps_cfg
    generic map (CLK_HZ => CLK_HZ, START_MS => 1, GAP_MS => 1)
    port map (clk => clk, reset_n => reset_n,
              gps_tx => tx, cfg_done => done);

    rx : process
        type buf_t is array (0 to 89) of std_logic_vector(7 downto 0);
        variable buf : buf_t;
        variable b   : std_logic_vector(7 downto 0);

        procedure clocks(n : integer) is
        begin
            for i in 1 to n loop
                wait until rising_edge(clk);
            end loop;
        end procedure;
    begin
        wait for 50 ns;
        reset_n <= '1';
        for p in 0 to 2 loop
            for k in 0 to 89 loop
                wait until tx = '0';
                clocks(BC(p) / 2);
                for i in 0 to 7 loop
                    clocks(BC(p));
                    b(i) := tx;
                end loop;
                clocks(BC(p));
                assert tx = '1' report "stop biti hatali" severity error;
                buf(k) := b;
            end loop;
            report "hiz " & integer'image(p) & ": 90 bayt, bas "
                & hx(buf(0)) & " " & hx(buf(1)) & " " & hx(buf(2)) & " "
                & hx(buf(3)) & ", checksum " & hx(buf(88)) & " "
                & hx(buf(89)) severity note;
        end loop;
        wait until done = '1';
        report "gps_cfg_sim bitti, cfg_done=1" severity note;
        wait;
    end process;

end sim;
