-- adc_fir_sim: yeni FIR (641 tap bant geciren, cikis 21 bit) + adc.vhd
--
-- ADC'ye iki ton verilir (her biri 1000 LSB genlik):
--   600 kHz : gecirme bandi (28 m). Cikis 1000 x 16 = 16000 olmali
--             (4 kesir bit: 1 ADC LSB = 16 cikis LSB).
--   5.3 MHz : alias bandi. /20 sonrasi 700 kHz'e katlanir (33 m);
--             filtre bastirmali (< 50, yani -50 dB'den iyi).
-- Sonra FIR kapatilir: ham ADC'de 5.3 MHz 700 kHz'te tam boy gorunur.
-- Vivado: sim_1'e ekle, top yap, Run Behavioral (yaklasik 1 ms).
-- Sonuc: "adc_fir_sim: GECTI"
-- 600 kHz ~8000 cikarsa IP Output Width 20 kalmis demektir (21 olmali).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity adc_fir_sim is
end adc_fir_sim;

architecture sim of adc_fir_sim is

    constant TCLK : time    := 25 ns;           -- 40 MHz
    constant FS   : real    := 40.0e6;
    constant FO   : real    := 2.0e6;           -- cikis (/20)
    constant NSMP : integer := 500;             -- bir chirp kadar ornek
    constant SKIP : integer := 60;              -- filtre dolsun (641/20)

    signal clk    : std_logic := '0';
    signal run    : boolean := true;
    signal adc    : std_logic_vector(11 downto 0) := (others => '0');
    signal fir_en : std_logic := '1';
    signal da, db : std_logic_vector(15 downto 0);
    signal valid  : std_logic;

    type rbuf is array (0 to NSMP - 1) of real;

    -- f frekansindaki genlik (N ornek, tam periyot)
    function amp(y : rbuf; f : real) return real is
        variable i, q : real := 0.0;
    begin
        for k in 0 to NSMP - 1 loop
            i := i + y(k) * cos(MATH_2_PI * f * real(k) / FO);
            q := q + y(k) * sin(MATH_2_PI * f * real(k) / FO);
        end loop;
        return 2.0 * sqrt(i * i + q * q) / real(NSMP);
    end function;

begin

    clk <= not clk after TCLK / 2 when run;

    dut : entity work.adc
    port map (
        clk        => clk,
        adc_data   => adc,
        data_a     => da,
        data_b     => db,
        valid      => valid,
        fir_enable => fir_en
    );

    -- ADC: 600 kHz + 5.3 MHz, 12 bit
    process
        variable k : integer := 0;
        variable x : real;
    begin
        wait until rising_edge(clk);
        x := 1000.0 * sin(MATH_2_PI * 0.6e6 * real(k) / FS)
           + 1000.0 * sin(MATH_2_PI * 5.3e6 * real(k) / FS + 0.7);
        adc <= std_logic_vector(to_signed(integer(round(x)), 12))
               after 2 ns;
        k := k + 1;
    end process;

    stim : process
        variable y    : rbuf;
        variable a6, a7 : real;
        variable errs : integer := 0;

        procedure grab is
            variable cnt : integer := 0;
        begin
            for s in 1 to SKIP loop
                wait until rising_edge(clk) and valid = '1';
            end loop;
            while cnt < NSMP loop
                wait until rising_edge(clk) and valid = '1';
                y(cnt) := real(to_integer(signed(da)));
                cnt := cnt + 1;
            end loop;
        end procedure;
    begin
        -- FIR acik
        grab;
        a6 := amp(y, 0.6e6);
        a7 := amp(y, 0.7e6);
        report "FIR acik : 600 kHz = " & integer'image(integer(a6))
             & " (beklenen 16000), 5.3 MHz->700 kHz = "
             & integer'image(integer(a7)) & " ("
             & integer'image(integer(20.0 * log10(a7 / 16000.0 + 1.0e-9)))
             & " dB)";
        if a6 < 15200.0 or a6 > 16800.0 then
            report "HATA: gecirme bandi genligi" severity error;
            errs := errs + 1;
        end if;
        if a7 > 50.0 then
            report "HATA: alias bastirilmadi" severity error;
            errs := errs + 1;
        end if;

        -- FIR kapali: ham ADC, katlanma oldugu gibi
        fir_en <= '0';
        grab;
        a6 := amp(y, 0.6e6);
        a7 := amp(y, 0.7e6);
        report "FIR kapali: 600 kHz = " & integer'image(integer(a6))
             & ", 5.3 MHz->700 kHz = " & integer'image(integer(a7))
             & " (filtresiz: katlanir)";

        if errs = 0 then
            report "adc_fir_sim: GECTI";
        else
            report "adc_fir_sim: KALDI" severity failure;
        end if;
        run <= false;
        wait;
    end process;

end sim;
