--------------------------------------------------------------------
-- xadc_port_sim: XADC okuyucu + paket testi
--
-- XADC yerine basit bir DRP modeli (asagidaki XADC entity'si):
-- adres 0/1/2/6 icin sabit sonuclar (45 C, 1.00 V, 1.80 V, 1.00 V),
-- DEN'den 3 saat sonra DRDY. Kontroller:
--   1) paket 6 kelime, isaretci ve baslik dogru
--   2) degerler dogru adreslerden, dogru siralamada
--   3) paketler RATE araliginda (zaman damgasi farki)
--   4) done gelmeden yeni paket yok (bekleme)
--------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- XADC DRP modeli (sadece simulasyon)
entity XADC is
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
end XADC;

architecture sim of XADC is
begin
    process(DCLK)
        variable d : integer range 0 to 3 := 0;
        variable a : std_logic_vector(6 downto 0);
    begin
        if rising_edge(DCLK) then
            DRDY <= '0';
            if DEN = '1' then
                a := DADDR;
                d := 3;
            elsif d > 0 then
                d := d - 1;
                if d = 0 then
                    DRDY <= '1';
                    case a is
                        when "0000000" => DO <= x"A1A0";  -- 45 C
                        when "0000001" => DO <= x"5550";  -- 1.00 V
                        when "0000010" => DO <= x"99A0";  -- 1.80 V
                        when "0000110" => DO <= x"5560";  -- 1.00 V
                        when others    => DO <= x"DEAD";
                    end case;
                end if;
            end if;
        end if;
    end process;
end sim;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity xadc_port_sim is
end xadc_port_sim;

architecture sim of xadc_port_sim is
    -- 40 MHz saat; hizli test icin CLK_HZ = 40000 -> periyot 1 ms
    constant CLK_HZ : integer := 40_000;

    signal clk     : std_logic := '0';
    signal reset_n : std_logic := '0';
    signal tb      : unsigned(63 downto 0) := (others => '0');
    signal avail   : std_logic;
    signal len     : std_logic_vector(4 downto 0);
    signal addr    : std_logic_vector(3 downto 0) := (others => '0');
    signal word    : std_logic_vector(31 downto 0);
    signal done    : std_logic := '0';
    signal run     : boolean := true;
begin
    clk <= not clk after 12.5 ns when run;

    process(clk)
    begin
        if rising_edge(clk) then
            tb <= tb + 1;
        end if;
    end process;

    dut : entity work.xadc_port
    generic map (CLK_HZ => CLK_HZ, RATE_HZ => 1)
    port map (
        clk => clk, reset_n => reset_n,
        timebase => std_logic_vector(tb),
        pkt_avail => avail, pkt_len => len, pkt_addr => addr,
        pkt_word => word, pkt_done => done
    );

    stim : process
        type pkt_t is array (0 to 5) of std_logic_vector(31 downto 0);
        variable p      : pkt_t;
        variable t, tl  : unsigned(63 downto 0) := (others => '0');
        variable errs   : integer := 0;

        procedure take is
        begin
            wait until rising_edge(clk) and avail = '1';
            assert len = "00110" report "HATA: uzunluk" severity error;
            for i in 0 to 5 loop
                addr <= std_logic_vector(to_unsigned(i, 4));
                wait until rising_edge(clk);
                wait until rising_edge(clk);
                p(i) := word;
            end loop;
            done <= '1';
            wait until rising_edge(clk);
            done <= '0';
            wait until rising_edge(clk);
        end procedure;
    begin
        wait for 100 ns;
        reset_n <= '1';

        for n in 1 to 3 loop
            take;
            t := unsigned(p(2)) & unsigned(p(3));
            if p(0) /= x"CACACACA" or p(1) /= x"04000008" then
                report "HATA: baslik" severity error;
                errs := errs + 1;
            end if;
            if p(4) /= x"A1A05550" or p(5) /= x"99A05560" then
                report "HATA: degerler " severity error;
                errs := errs + 1;
            end if;
            if n > 1 then
                report "paket " & integer'image(n) & ": aralik "
                     & integer'image(to_integer(t - tl)) & " saat";
                if to_integer(t - tl) < CLK_HZ
                   or to_integer(t - tl) > CLK_HZ + 100 then
                    report "HATA: aralik" severity error;
                    errs := errs + 1;
                end if;
            end if;
            tl := t;
        end loop;
        report "degerler: sicaklik A1A0 (45 C), VCCINT 5550, "
             & "VCCAUX 99A0, VCCBRAM 5560";

        -- done verilmezse paket bekler, yenisi gelmez
        wait until rising_edge(clk) and avail = '1';
        wait for 3 ms;
        if avail /= '1' then
            report "HATA: paket kayboldu" severity error;
            errs := errs + 1;
        end if;
        report "done yok: paket bekliyor";

        if errs = 0 then
            report "xadc_port_sim: GECTI";
        else
            report "xadc_port_sim: " & integer'image(errs) & " HATA"
                severity error;
        end if;
        run <= false;
        wait;
    end process;
end sim;
