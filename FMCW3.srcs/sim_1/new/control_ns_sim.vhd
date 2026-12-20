-- control_ns_sim: chirp boyu sabit mi? (NUM_SAMPLES sayaci + PAD)
--
-- Ramp 10000 saat (250 us), gap 400 saat; adc_valid 20 saatte bir.
-- valid fazi 0..19 taranir. Her fazda chirp basina kelime sayilir
-- (sd_word/sd_wen: FIFO'ya yazilan her kelimenin kopyasi).
--   num_samples = 500 : her fazda 500 beklenir
--   num_samples = 0   : eski davranis (bazi fazlarda 499) - sadece rapor
-- Sonuc: "control_ns_sim: GECTI"
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity control_ns_sim is
end control_ns_sim;

architecture sim of control_ns_sim is

    constant TCLK  : time    := 25 ns;      -- 40 MHz
    constant RAMP  : integer := 10000;      -- 250 us
    constant GAP   : integer := 400;        -- 10 us
    constant DEC   : integer := 20;         -- 40 Msps / 2 Msps

    signal clk      : std_logic := '0';
    signal reset_n  : std_logic := '0';
    signal muxout   : std_logic := '1';
    signal valid    : std_logic := '0';
    signal s_ns     : std_logic_vector(15 downto 0) := (others => '0');
    signal phase    : integer := 0;
    signal sd_word  : std_logic_vector(31 downto 0);
    signal sd_wen   : std_logic;
    signal run      : boolean := true;

    -- monitor sonucu: son chirp'in kelime sayisi
    signal last_len : integer := -1;
    signal n_chirp  : integer := 0;

begin

    clk <= not clk after TCLK / 2 when run;

    dut : entity work.control
    port map (
        clk                        => clk,
        reset_n                    => reset_n,
        soft_reset_n               => '1',
        muxout                     => muxout,
        adc_data_a                 => x"0001",
        adc_data_b                 => x"0002",
        adc_valid                  => valid,
        send_data_type             => '0',      -- test sayaci
        adc_oe                     => open,
        adc_shdn                   => open,
        pa_en                      => open,
        pa_mode                    => '0',
        config_done                => '1',
        usb_tx_wr_en               => open,
        usb_tx_wr_data             => open,
        usb_tx_wr_full             => '0',
        usb_tx_wr_ack              => '0',
        usb_tx_wr_ovf              => '0',
        usb_rx_rd_empty            => '1',
        usb_rx_rd_data             => x"00",
        usb_rx_rd_en               => open,
        microblaze_ramp_configured => '1',
        microblaze_sampling_done   => '0',
        ramp_done                  => open,
        timebase                   => (others => '0'),
        stop_req                   => open,
        sens_avail                 => '0',
        sens_len                   => "00000",
        sens_addr                  => open,
        sens_word                  => (others => '0'),
        sens_done                  => open,
        sd_word                    => sd_word,
        sd_wen                     => sd_wen,
        sd_mode                    => '0',
        num_samples                => s_ns
    );

    -- ADF4159 MUXOUT: ramp sirasinda 0, gap'te 1
    process
    begin
        wait until reset_n = '1';
        while run loop
            muxout <= '0';
            for i in 1 to RAMP loop
                wait until rising_edge(clk);
            end loop;
            muxout <= '1';
            for i in 1 to GAP loop
                wait until rising_edge(clk);
            end loop;
        end loop;
        wait;
    end process;

    -- FIR valid: 20 saatte bir, faz 'phase' (ramp'e gore kayar)
    process
        variable c : integer := 0;
    begin
        wait until rising_edge(clk);
        if (c mod DEC) = phase then
            valid <= '1';
        else
            valid <= '0';
        end if;
        c := c + 1;
        if c = (RAMP + GAP) then
            c := 0;                             -- PRI = 520 x 20: faz sabit
        end if;
    end process;

    -- header ile trailer arasindaki kelimeleri say
    process
        variable inside : boolean := false;
        variable cnt    : integer := 0;
    begin
        wait until rising_edge(clk);
        if sd_wen = '1' then
            if sd_word = x"C8C8C8C8" then
                inside := true;
                cnt    := 0;
            elsif sd_word = x"C9C9C9C9" and inside then
                inside   := false;
                last_len <= cnt;
                n_chirp  <= n_chirp + 1;
            elsif inside then
                cnt := cnt + 1;
            end if;
        end if;
    end process;

    stim : process
        variable errs  : integer := 0;
        variable short : integer := 0;
        variable k0    : integer;

        procedure measure(p : integer; n : integer; check : boolean) is
        begin
            phase <= p;
            s_ns  <= std_logic_vector(to_unsigned(n, 16));
            -- 2 chirp otursun, 3.'yu olc
            k0 := n_chirp;
            wait until n_chirp = k0 + 3;
            if check and last_len /= n then
                report "HATA faz " & integer'image(p) & ": "
                     & integer'image(last_len) & " ornek" severity error;
                errs := errs + 1;
            end if;
            if not check and last_len /= 500 then
                short := short + 1;
                report "eski davranis faz " & integer'image(p) & ": "
                     & integer'image(last_len) & " ornek";
            end if;
        end procedure;
    begin
        reset_n <= '0';
        wait for 200 ns;
        reset_n <= '1';

        -- eski davranis (sayac kapali): kac fazda chirp kisa?
        for p in 0 to DEC - 1 loop
            measure(p, 0, false);
        end loop;
        report "eski davranis: 20 fazin " & integer'image(short)
             & " tanesinde chirp 500 degil";

        -- yeni: NUM_SAMPLES = 500, her faz
        for p in 0 to DEC - 1 loop
            measure(p, 500, true);
        end loop;
        -- daha kisa ayar: fazlasi atilmali
        measure(7, 400, true);

        if errs = 0 then
            report "control_ns_sim: GECTI";
        else
            report "control_ns_sim: KALDI (" & integer'image(errs) & ")"
                severity failure;
        end if;
        run <= false;
        wait;
    end process;

end sim;
