-- gps_sim: gps_port + control birlikte (3a)
--
-- Sim hizli olsun diye UART 4 Mbaud (bit basina 10 saat).
-- Senaryo:
--   - 'C' ile akis baslar, ramp'ler 3.3 us arayla gelir
--   - GPS'ten 20 byte gelir: B5 62 01 07 00 01 02 ... (UBX basi)
--   - ramp ortasinda bir PPS darbesi
-- Beklenen: her chirp trailer'indan sonra bir CACACACA paketi.
--   Paket o ana kadar gelen GPS byte'larini tasir (tip 2), byte
--   sirasi B5 62 01 07 00 01 02 ... olmali. 7 us'deki PPS kenari
--   ayri bir paket (tip 1), zamani ~282 (280 + 2 saat senkron).
--   run 31us sonunda konsolda: "paket sayisi = 8"
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gps_sim is
end gps_sim;

architecture sim of gps_sim is

    constant BIT_T : time := 250 ns;    -- 4 Mbaud

    signal clk      : std_logic := '0';
    signal reset_n  : std_logic := '0';
    signal muxout   : std_logic := '1';
    signal valid    : std_logic := '0';
    signal adc_a    : std_logic_vector(15 downto 0) := (others => '0');
    signal timebase : unsigned(63 downto 0) := (others => '0');

    signal gps_rx   : std_logic := '1';
    signal gps_pps  : std_logic := '0';

    signal s_avail  : std_logic;
    signal s_len    : std_logic_vector(3 downto 0);
    signal s_addr   : std_logic_vector(2 downto 0);
    -- control 16 kelimelik arayuz (imu_port ile ayni)
    signal s_len5   : std_logic_vector(4 downto 0);
    signal s_addr4  : std_logic_vector(3 downto 0);
    signal s_word   : std_logic_vector(31 downto 0);
    signal s_done   : std_logic;
    signal n_pkt    : integer := 0;

    signal rx_empty : std_logic := '1';
    signal rx_data  : std_logic_vector(7 downto 0) := x"00";
    signal rx_load  : std_logic := '0';
    signal tx_ack   : std_logic := '0';

    signal adc_oe, adc_shdn         : std_logic_vector(1 downto 0);
    signal pa_en, rx_rd_en, ramp_d  : std_logic;
    signal tx_wr_en, stop_r         : std_logic;
    signal tx_wr_data               : std_logic_vector(7 downto 0);

begin

    s_len5 <= '0' & s_len;
    s_addr <= s_addr4(2 downto 0);


    clk <= not clk after 12.5 ns;

    process(clk)
    begin
        if rising_edge(clk) then
            timebase <= timebase + 1;
            tx_ack   <= tx_wr_en;
            if rx_load = '1' then
                rx_empty <= '0';
            elsif rx_rd_en = '1' then
                rx_empty <= '1';
            end if;
            if s_done = '1' then
                n_pkt <= n_pkt + 1;
            end if;
        end if;
    end process;

    gps : entity work.gps_port
    generic map (CLK_HZ => 40_000_000, BAUD => 4_000_000)
    port map (
        clk       => clk,
        reset_n   => reset_n,
        gps_rx    => gps_rx,
        gps_pps   => gps_pps,
        timebase  => std_logic_vector(timebase),
        pkt_avail => s_avail,
        pkt_len   => s_len,
        pkt_addr  => s_addr,
        pkt_word  => s_word,
        pkt_done  => s_done
    );

    dut : entity work.control
    port map (
        clk                        => clk,
        reset_n                    => reset_n,
        soft_reset_n               => '1',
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
        microblaze_sampling_done   => '0',
        ramp_done                  => ramp_d,
        timebase                   => std_logic_vector(timebase),
        stop_req                   => stop_r,
        sens_avail                 => s_avail,
        sens_len                   => s_len5,
        sens_addr                  => s_addr4,
        sens_word                  => s_word,
        sens_done                  => s_done
    );

    -- GPS: 20 byte, 8N1
    gps_tx : process
        procedure uart(b : std_logic_vector(7 downto 0)) is
        begin
            gps_rx <= '0';
            wait for BIT_T;
            for i in 0 to 7 loop
                gps_rx <= b(i);
                wait for BIT_T;
            end loop;
            gps_rx <= '1';
            wait for BIT_T;
        end procedure;
    begin
        wait for 1 us;
        uart(x"B5");
        uart(x"62");
        uart(x"01");
        uart(x"07");
        for i in 0 to 15 loop
            uart(std_logic_vector(to_unsigned(i, 8)));
        end loop;
        wait;
    end process;

    -- PPS: 7 us'de 1 us'lik darbe
    pps : process
    begin
        wait for 7 us;
        gps_pps <= '1';
        wait for 1 us;
        gps_pps <= '0';
        wait;
    end process;

    -- radar: ramp'ler
    stim : process
        procedure ramp is
        begin
            wait for 1 us;
            wait until rising_edge(clk);
            muxout <= '0';
            for k in 1 to 4 loop
                for q in 1 to 19 loop
                    wait until rising_edge(clk);
                end loop;
                adc_a <= std_logic_vector(to_unsigned(k, 16));
                valid <= '1';
                wait until rising_edge(clk);
                valid <= '0';
            end loop;
            wait for 200 ns;
            wait until rising_edge(clk);
            muxout <= '1';
        end procedure;
    begin
        wait for 100 ns;
        reset_n <= '1';
        wait until rising_edge(clk);
        rx_data <= x"43";      -- 'C'
        rx_load <= '1';
        wait until rising_edge(clk);
        rx_load <= '0';

        for r in 0 to 8 loop
            ramp;
        end loop;

        wait for 1 us;
        report "paket sayisi = " & integer'image(n_pkt) severity note;
        report "gps_sim bitti" severity note;
        wait;
    end process;

end sim;
