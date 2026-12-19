-- control_sim: control.vhd testi (eski control_sim'in yerine).
-- Her rampta 4 ADC ornegi (1,2,3,4) gelir.
-- Beklenen FIFO yazimi (ilk ramp atlanir):
--   C8C8C8C8, 00010000 .. 00040000, C9C9C9C9, zaman_ust, zaman_alt
--
-- Senaryo:
--   1) ramp 0..2     : normal kayit (ramp 0 atlanir)
--   2) ramp 3        : ortasinda sampling_done=1 -> ramp + trailer
--                      biter, FSM WAIT_SOFT_RESET'e gecer
--   3) ramp 4        : bekleme durumunda, hicbir sey yazilmamali
--   4) soft reset    : sampling_done=0, FSM bastan baslar
--   5) ramp 5..6     : ramp 5 atlanir, ramp 6 yazilir; zaman
--                      soft reset'te sifirlanmadan devam eder
--
-- USB komutlari (2. adim):
--   500 ns  'C' -> akis baslar
--   ramp 1  '=' -> akis surerken yok sayilir (stop_req yok)
--   ramp 2  'S' -> stop_req tek saatlik darbe
--   Sonda konsola "stop_req darbe sayisi = 1" yazmali.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity control_sim is
end control_sim;

architecture sim of control_sim is

    signal clk      : std_logic := '0';
    signal reset_n  : std_logic := '0';
    signal muxout   : std_logic := '1';
    signal valid    : std_logic := '0';

    -- USB RX: tek byte'lik basit FIFO modeli
    signal rx_empty : std_logic := '1';
    signal rx_data  : std_logic_vector(7 downto 0) := x"00";
    signal rx_load  : std_logic := '0';
    signal tx_ack   : std_logic := '0';
    signal stop_r   : std_logic;
    signal n_stop   : integer := 0;
    signal soft_rst_n : std_logic := '1';
    signal mb_done  : std_logic := '0';
    signal adc_a    : std_logic_vector(15 downto 0) := (others => '0');

    -- top_module'deki s_timebase ile ayni sayac
    signal timebase : unsigned(63 downto 0) := (others => '0');

    -- kullanilmayan cikislar
    signal adc_oe, adc_shdn         : std_logic_vector(1 downto 0);
    signal pa_en, rx_rd_en, ramp_d  : std_logic;
    signal tx_wr_en                 : std_logic;
    signal tx_wr_data               : std_logic_vector(7 downto 0);

begin

    -- 40 MHz saat
    clk <= not clk after 12.5 ns;

    process(clk)
    begin
        if rising_edge(clk) then
            timebase <= timebase + 1;
        end if;
    end process;

    dut : entity work.control
    port map (
        clk                        => clk,
        reset_n                    => reset_n,
        soft_reset_n               => soft_rst_n,
        muxout                     => muxout,
        adc_data_a                 => adc_a,
        adc_data_b                 => x"0000",
        adc_valid                  => valid,
        send_data_type             => '1',
        adc_oe                     => adc_oe,
        adc_shdn                   => adc_shdn,
        pa_en                      => pa_en,
        pa_mode                    => '0',
        config_done                => '1',
        usb_tx_wr_en               => tx_wr_en,
        usb_tx_wr_data             => tx_wr_data,
        usb_tx_wr_full             => '0',
        usb_tx_wr_ack              => tx_ack,
        usb_tx_wr_ovf              => '0',
        usb_rx_rd_empty            => rx_empty,
        usb_rx_rd_data             => rx_data,
        usb_rx_rd_en               => rx_rd_en,
        microblaze_ramp_configured => '1',
        microblaze_sampling_done   => mb_done,
        ramp_done                  => ramp_d,
        timebase                   => std_logic_vector(timebase),
        stop_req                   => stop_r
    );

    -- USB TX: her yazmayi bir saat sonra onayla
    -- USB RX: okununca (rd_en) FIFO bosalir
    -- stop_req darbelerini say
    usb_model : process(clk)
    begin
        if rising_edge(clk) then
            tx_ack <= tx_wr_en;
            if rx_load = '1' then
                rx_empty <= '0';
            elsif rx_rd_en = '1' then
                rx_empty <= '1';
            end if;
            if stop_r = '1' then
                n_stop <= n_stop + 1;
            end if;
        end if;
    end process;

    -- sahte radar: muxout '0' = ramp, '1' = gap
    stim : process

        -- PC'den tek byte gonder
        procedure usb_send(b : std_logic_vector(7 downto 0)) is
        begin
            wait until rising_edge(clk);
            rx_data <= b;
            rx_load <= '1';
            wait until rising_edge(clk);
            rx_load <= '0';
        end procedure;

        -- bir ramp: 1 us gap, sonra 4 ornekli ramp.
        -- done_mid = true ise ramp ortasinda sampling_done verilir.
        procedure ramp(done_mid : boolean) is
        begin
            wait for 1 us;
            wait until rising_edge(clk);
            muxout <= '0';

            -- 4 ornek, 2 MSPS = her 20 saatte bir
            for k in 1 to 4 loop
                for q in 1 to 19 loop
                    wait until rising_edge(clk);
                end loop;
                adc_a <= std_logic_vector(to_unsigned(k, 16));
                valid <= '1';
                wait until rising_edge(clk);
                valid <= '0';
                if done_mid and k = 2 then
                    mb_done <= '1';
                end if;
            end loop;

            wait for 200 ns;
            wait until rising_edge(clk);
            muxout <= '1';
        end procedure;

    begin
        wait for 100 ns;
        reset_n <= '1';

        -- akisi baslat
        wait for 400 ns;
        usb_send(x"43");   -- 'C'

        -- 1) normal kayit; araya komut byte'lari
        ramp(false);
        usb_send(x"3D");   -- '=': yok sayilmali
        ramp(false);
        usb_send(x"53");   -- 'S': stop_req darbesi
        ramp(false);

        -- 2) ramp ortasinda MicroBlaze "bitti" der
        ramp(true);

        -- 3) beklerken gelen ramp yazilmamali
        ramp(false);

        -- 4) soft reset (MicroBlaze gpio bit 4)
        wait for 500 ns;
        mb_done    <= '0';
        soft_rst_n <= '0';
        wait for 200 ns;
        soft_rst_n <= '1';

        -- 5) yeniden kayit
        ramp(false);
        ramp(false);

        wait for 1 us;
        report "stop_req darbe sayisi = " & integer'image(n_stop)
            severity note;
        report "control_sim bitti" severity note;
        wait;
    end process;

end sim;
