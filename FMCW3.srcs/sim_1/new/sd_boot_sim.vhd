----------------------------------------------------------------------------------
-- sd_boot_sim.vhd : sd_boot + config yolu testbench (SD-4)
--
-- top_module'deki baglanti aynen kurulur: config modulu paketi USB alici
-- FIFO'sundan ya da (SD modunda) sd_boot'tan alir; okudugu baytlar
-- kayit basligi icin yakalanir. MicroBlaze yerine AXI-Stream cikisi
-- (fiforx) dinlenir. BOOT_WAIT sim icin kisa: 4000 saat (100 us).
--
-- Senaryo:
--   1) USB yok, kartta ayar var -> 100 us sonra SD modu, config 24 bayti
--      karttan alir, MicroBlaze'e giden paket = karttaki paket,
--      yakalanan paket ayni. Sonra PC baglanir ('S'): SD modu biter.
--   2) Reset, PC ilk 100 us icinde paket yollar -> USB modu, paket USB'den.
--   3) Reset, ayarda "PPS bekle": PPS gelmeden paket verilmemeli.
-- Beklenen son satir: "sd_boot_sim: GECTI"
-- Calistir: run 2 ms
----------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sd_boot_sim is
end sd_boot_sim;

architecture sim of sd_boot_sim is

    signal clk40   : std_logic := '0';
    signal clk100  : std_logic := '0';
    signal reset_n : std_logic := '0';
    signal done    : boolean := false;

    -- USB alici FIFO'su taklidi (standart okuma: rd_en'den sonra veri)
    type q_t is array (0 to 63) of std_logic_vector(7 downto 0);
    signal usb_q    : q_t;
    signal usb_n    : integer := 0;     -- kuyruktaki bayt
    signal usb_rp   : integer := 0;
    signal usb_dout : std_logic_vector(7 downto 0) := (others => '0');
    signal usb_empty : std_logic;
    signal usb_rd   : std_logic;

    -- kart ayari
    signal cfg_valid : std_logic := '0';
    signal cfg_pkt   : std_logic_vector(191 downto 0);
    signal cfg_flags : std_logic_vector(7 downto 0) := x"00";
    signal pps       : std_logic := '0';

    -- sd_boot
    signal sd_mode, src_act, src_empty : std_logic;
    signal src_data : std_logic_vector(7 downto 0);
    signal bdbg     : std_logic_vector(2 downto 0);

    -- config
    signal cfg_empty, cfg_rd : std_logic;
    signal cfg_data   : std_logic_vector(7 downto 0);
    signal cfg_done   : std_logic;
    signal ctl_rd     : std_logic := '0';
    signal tdata      : std_logic_vector(31 downto 0);
    signal tlast, tvalid : std_logic;

    -- yakalama (top_module ile ayni)
    signal cap, used  : std_logic_vector(191 downto 0) := (others => '0');
    signal rd_d, done_d : std_logic := '0';

    -- MicroBlaze'e giden baytlar
    signal mb       : std_logic_vector(191 downto 0) := (others => '0');
    signal mb_n     : integer := 0;
    signal errs     : integer := 0;

    function pkt(base : integer) return std_logic_vector is
        variable v : std_logic_vector(191 downto 0);
    begin
        v(191 downto 176) := x"3D3D";
        for i in 2 to 23 loop
            v(191 - 8 * i downto 184 - 8 * i) :=
                std_logic_vector(to_unsigned((base + i) mod 256, 8));
        end loop;
        return v;
    end function;

begin

    clk40  <= not clk40  after 12.5 ns when not done;
    clk100 <= not clk100 after 5 ns    when not done;

    usb_empty <= '1' when usb_rp >= usb_n else '0';

    -- USB FIFO okuma
    process(clk40)
    begin
        if rising_edge(clk40) then
            if reset_n = '0' then
                usb_rp <= 0;
            elsif usb_rd = '1' and usb_rp < usb_n then
                usb_dout <= usb_q(usb_rp);
                usb_rp   <= usb_rp + 1;
            end if;
        end if;
    end process;

    boot : entity work.sd_boot
    generic map (BOOT_WAIT => 4000, SEC_TICKS => 400, PPS_MAX => 5)
    port map (
        clk => clk40, reset_n => reset_n, usb_empty => usb_empty,
        cfg_valid => cfg_valid, cfg_pkt => cfg_pkt, cfg_flags => cfg_flags,
        pps => pps, sd_mode => sd_mode, src_active => src_act,
        src_empty => src_empty, src_data => src_data, src_rd_en => cfg_rd,
        dbg => bdbg
    );

    -- top_module'deki mux
    cfg_data  <= src_data when src_act = '1' else usb_dout;
    cfg_empty <= src_empty when src_act = '1' else
                 usb_empty when cfg_done = '0' else '1';
    usb_rd    <= ctl_rd when cfg_done = '1' else cfg_rd and not src_act;

    conf : entity work.config
    port map (
        clk_40mhz => clk40, clk_100mhz => clk100, reset_n => reset_n,
        soft_reset_n => '1',
        usb_rx_empty => cfg_empty, usb_rx_readdata => cfg_data,
        usb_rx_read_en => cfg_rd, config_done => cfg_done,
        fifotx_tdata => (others => '0'), fifotx_tlast => '0',
        fifotx_tready => open, fifotx_tvalid => '0',
        fiforx_tdata => tdata, fiforx_tlast => tlast,
        fiforx_tready => '1', fiforx_tvalid => tvalid
    );

    -- top_module'deki yakalama
    process(clk40)
    begin
        if rising_edge(clk40) then
            rd_d   <= cfg_rd;
            done_d <= cfg_done;
            if rd_d = '1' then
                cap <= cap(183 downto 0) & cfg_data;
            end if;
            if cfg_done = '1' and done_d = '0' then
                used <= cap;
            end if;
        end if;
    end process;

    -- MicroBlaze tarafi: AXI-Stream baytlari
    process(clk100)
    begin
        if rising_edge(clk100) then
            if reset_n = '0' then
                mb_n <= 0;
            elsif tvalid = '1' then
                mb   <= mb(183 downto 0) & tdata(7 downto 0);
                mb_n <= mb_n + 1;
            end if;
        end if;
    end process;

    main : process

        procedure usb_send(v : std_logic_vector(191 downto 0); n : integer) is
        begin
            for i in 0 to n - 1 loop
                usb_q(usb_n) <= v(191 - 8 * i downto 184 - 8 * i);
                usb_n <= usb_n + 1;
                wait until rising_edge(clk40);
            end loop;
        end procedure;

        procedure check(c : boolean; m : string) is
        begin
            if not c then
                report "HATA: " & m severity error;
                errs <= errs + 1;
            else
                report "tamam: " & m;
            end if;
        end procedure;

        procedure do_reset is
        begin
            reset_n <= '0';
            usb_n   <= 0;
            wait for 200 ns;
            reset_n <= '1';
        end procedure;

    begin
        -- 1) SD modu
        cfg_pkt   <= pkt(16#40#);
        cfg_valid <= '1';
        do_reset;
        wait for 90 us;
        check(sd_mode = '0', "1: 5 s dolmadan SD modu yok");
        wait for 30 us;
        check(sd_mode = '1', "1: SD modu acildi");
        wait for 20 us;
        check(cfg_done = '1', "1: config_done");
        check(mb_n = 24 and mb = pkt(16#40#),
              "1: MicroBlaze'e karttaki paket gitti");
        check(used = pkt(16#40#), "1: kayit basligi paketi yakalandi");
        -- PC baglanir: 'S'
        usb_q(0) <= x"53";
        usb_n    <= 1;
        wait for 1 us;
        check(sd_mode = '0', "1: PC baglaninca SD modu bitti");

        -- 2) USB modu
        do_reset;
        wait for 20 us;
        usb_send(pkt(16#55#), 24);
        wait for 20 us;
        check(sd_mode = '0' and cfg_done = '1', "2: USB modu, config_done");
        check(mb_n = 24 and mb = pkt(16#55#),
              "2: MicroBlaze'e USB paketi gitti");
        wait for 150 us;
        check(sd_mode = '0', "2: 5 s sonra da USB modunda");
        check(used = pkt(16#55#), "2: yakalanan paket USB paketi");

        -- 3) PPS bekle
        cfg_flags <= x"01";
        cfg_pkt   <= pkt(16#66#);
        do_reset;
        wait for 140 us;
        check(cfg_done = '0' and sd_mode = '0', "3: PPS gelmeden bekliyor");
        pps <= '1';
        wait for 1 us;
        pps <= '0';
        wait for 20 us;
        check(sd_mode = '1' and cfg_done = '1' and mb = pkt(16#66#),
              "3: PPS ile SD modu ve paket");

        if errs = 0 then
            report "sd_boot_sim: GECTI";
        else
            report "sd_boot_sim: KALDI" severity error;
        end if;
        done <= true;
        wait;
    end process;

end sim;
