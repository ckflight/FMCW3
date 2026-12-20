-- imu_port_sim: imu_port + ICM-20602 SPI slave modeli (mod 3)
--
-- 1) Acilis: reset, WHO_AM_I, 10 ayar yazmasi beklenen sirada mi
-- 2) DATA_RDY 250 Hz (INT_STATUS sorgusu): paketler (16 kelime)
--    dogru mu, ornekler ardisik mi, paket zamanlari 4 x 4 ms
--    aralikli mi, eksen sirasi dogru mu, DATA_RDY -> okuma gecikmesi
-- 3) DATA_RDY gelmiyor: zamanlayiciyla okuma (bayrak bit2, 125 Hz)
-- 4) WHO_AM_I yanlis (sensor yok): bayrak bit0
-- Sonuc: "imu_port_sim: GECTI"
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity imu_port_sim is
end imu_port_sim;

architecture sim of imu_port_sim is

    constant TCLK : time := 25 ns;

    signal clk     : std_logic := '0';
    signal run     : boolean := true;
    signal reset_n : std_logic := '0';
    signal sclk, mosi, cs_n : std_logic;
    signal miso    : std_logic := '1';
    signal rdy     : std_logic := '0';  -- INT_STATUS bit0
    signal rdy_tb  : unsigned(63 downto 0) := (others => '0');
    signal clr     : std_logic := '0';  -- herhangi bir okuma
    signal lat_max : integer := 0;      -- DATA_RDY -> 0x3B (clk)
    signal int_on  : boolean := true;
    signal who     : std_logic_vector(7 downto 0) := x"12";
    signal tb      : unsigned(63 downto 0) := (others => '0');

    signal avail   : std_logic;
    signal len     : std_logic_vector(4 downto 0);
    signal addr    : std_logic_vector(3 downto 0) := (others => '0');
    signal word    : std_logic_vector(31 downto 0);
    signal done    : std_logic := '0';

    signal sample  : integer := 0;      -- her veri okumasinda artar
    signal d_read  : std_logic := '0';  -- 0x3B okundu darbesi
    signal n_wr    : integer := 0;
    signal wr_err  : integer := 0;

    type exp_t is array (0 to 10) of std_logic_vector(15 downto 0);
    constant EXP : exp_t := (x"6B80", x"6B01", x"7040", x"6C00",
                             x"1A03", x"1B18", x"1C10", x"1D03",
                             x"1903", x"3730", x"3801");

    -- ornek k: gx gy gz = k, k+1, k+2 ; ax ay az = -k, 1000, 8192
    function reg_val(r : integer; k : integer; w : std_logic_vector;
                     d : std_logic) return std_logic_vector is
        variable v : signed(15 downto 0);
    begin
        case r is
            when 16#3B# | 16#3C# => v := to_signed(-k, 16);
            when 16#3D# | 16#3E# => v := to_signed(1000, 16);
            when 16#3F# | 16#40# => v := to_signed(8192, 16);
            when 16#41# | 16#42# => v := to_signed(25, 16);   -- sicaklik
            when 16#43# | 16#44# => v := to_signed(k, 16);
            when 16#45# | 16#46# => v := to_signed(k + 1, 16);
            when 16#47# | 16#48# => v := to_signed(k + 2, 16);
            when 16#75#          => return w;
            when 16#3A#          => return "0000000" & d;
            when others          => return x"00";
        end case;
        if r mod 2 = 1 then
            return std_logic_vector(v(15 downto 8));
        else
            return std_logic_vector(v(7 downto 0));
        end if;
    end function;

begin

    clk <= not clk after TCLK / 2 when run;

    process(clk)
    begin
        if rising_edge(clk) then
            tb <= tb + 1;
        end if;
    end process;

    dut : entity work.imu_port
    generic map (BOOT_MS => 1, ODR_HZ => 250)
    port map (
        clk => clk, reset_n => reset_n,
        sclk => sclk, mosi => mosi, miso => miso, cs_n => cs_n,
        timebase => std_logic_vector(tb),
        pkt_avail => avail, pkt_len => len, pkt_addr => addr,
        pkt_word => word, pkt_done => done, dbg => open
    );

    ----------------------------------------------------------------
    -- ICM-20602 SPI slave: yukselen kenarda okur, dusende yazar
    ----------------------------------------------------------------
    slave : process
        variable a    : std_logic_vector(7 downto 0);
        variable b    : std_logic_vector(7 downto 0);
        variable ptr  : integer;
        variable v    : std_logic_vector(7 downto 0);
        variable k    : integer;
    begin
        wait until cs_n = '0';
        -- adres bayti
        for i in 7 downto 0 loop
            wait until rising_edge(sclk) or cs_n = '1';
            a(i) := mosi;
        end loop;
        ptr := to_integer(unsigned(a(6 downto 0)));
        k   := sample;
        if a(7) = '1' then
            -- okuma: her dusen kenarda bir bit
            if ptr = 16#3B# then
                d_read <= '1', '0' after 50 ns;
                if int_on and
                   to_integer(tb - rdy_tb) > lat_max then
                    lat_max <= to_integer(tb - rdy_tb);
                end if;
            end if;
            rd : loop
                v := reg_val(ptr, k, who, rdy);
                for i in 7 downto 0 loop
                    wait until falling_edge(sclk) or cs_n = '1';
                    exit rd when cs_n = '1';
                    miso <= v(i);
                end loop;
                ptr := ptr + 1;
            end loop;
            miso <= '1';
            -- latch + any-read clear: okuma bitince temizlenir
            clr  <= '1', '0' after 50 ns;
        else
            -- yazma: veri baytlari
            wr : loop
                for i in 7 downto 0 loop
                    wait until rising_edge(sclk) or cs_n = '1';
                    exit wr when cs_n = '1';
                    b(i) := mosi;
                end loop;
                -- ikinci acilista liste bastan (mod 11)
                if EXP(n_wr mod 11) /=
                   (std_logic_vector(to_unsigned(ptr, 8)) & b) then
                    wr_err <= wr_err + 1;
                    report "beklenmeyen yazma " &
                        to_hstring(std_logic_vector(to_unsigned(ptr, 8)) & b)
                        severity error;
                end if;
                n_wr <= n_wr + 1;
                ptr  := ptr + 1;
            end loop;
        end if;
        if cs_n = '0' then
            wait until cs_n = '1';
        end if;
    end process;

    -- her veri okumasinda yeni ornek
    process(d_read)
    begin
        if rising_edge(d_read) then
            sample <= sample + 1;
        end if;
    end process;

    -- DATA_RDY: 250 Hz, herhangi bir okuma ile temizlenir
    gi : process
        variable nxt : time := 4 ms;
    begin
        wait for nxt - now;
        nxt := nxt + 4 ms;
        if not run then
            wait;
        end if;
        if int_on then
            rdy    <= '1';
            rdy_tb <= tb;
            wait until clr = '1' for 3.9 ms;
            rdy    <= '0';
        end if;
    end process;

    ----------------------------------------------------------------
    -- control.vhd yerine: paketi oku, kontrol et
    ----------------------------------------------------------------
    stim : process
        type pk_t is array (0 to 15) of std_logic_vector(31 downto 0);
        variable p      : pk_t;
        variable errs   : integer := 0;
        variable last_k : integer := -1;
        variable last_t : unsigned(63 downto 0) := (others => '0');
        variable t      : unsigned(63 downto 0);
        variable k      : integer;
        variable dt     : real;

        procedure get(variable pp : out pk_t) is
        begin
            wait until rising_edge(clk) and avail = '1';
            for i in 0 to 15 loop
                addr <= std_logic_vector(to_unsigned(i, 4));
                wait until rising_edge(clk);
                pp(i) := word;
            end loop;
            done <= '1';
            wait until rising_edge(clk);
            done <= '0';
        end procedure;
    begin
        wait for 200 ns;
        reset_n <= '1';

        -- 1) reset + ayar
        wait until n_wr = 11 for 20 ms;
        wait for 100 us;
        if n_wr /= 11 or wr_err /= 0 then
            report "HATA: ayar yazmalari " & integer'image(n_wr)
                severity error;
            errs := errs + 1;
        else
            report "acilis: reset + 10 ayar dogru yazildi";
        end if;

        -- 2) DATA_RDY sorgusu ile 4 paket
        for n in 1 to 4 loop
            get(p);
            k := to_integer(signed(p(4)(31 downto 16)));
            t := unsigned(p(2)) & unsigned(p(3));
            -- bayrak D8: olcek gecerli, ivme 8 g, gyro 2000 dps
            if p(0) /= x"CACACACA" or p(1) /= x"03D80130" then
                report "HATA: baslik " & to_hstring(p(1)) severity error;
                errs := errs + 1;
            end if;
            for s in 0 to 3 loop
                -- gx gy | gz ax | ay az
                if to_integer(signed(p(4 + 3 * s)(31 downto 16))) /= k + s
                   or to_integer(signed(p(4 + 3 * s)(15 downto 0)))
                      /= k + s + 1
                   or to_integer(signed(p(5 + 3 * s)(31 downto 16)))
                      /= k + s + 2
                   or to_integer(signed(p(5 + 3 * s)(15 downto 0)))
                      /= -(k + s)
                   or p(6 + 3 * s) /= x"03E82000" then
                    report "HATA: ornek " & integer'image(s) & " "
                        & to_hstring(p(4 + 3 * s)) & " "
                        & to_hstring(p(5 + 3 * s)) & " "
                        & to_hstring(p(6 + 3 * s)) severity error;
                    errs := errs + 1;
                end if;
            end loop;
            if last_k >= 0 then
                dt := real(to_integer(t - last_t)) / 40.0e3;
                report "paket " & integer'image(n) & ": ilk ornek "
                     & integer'image(k) & ", aralik "
                     & integer'image(integer(dt * 10.0)) & "/10 ms";
                if k /= last_k + 4 or abs (dt - 16.0) > 0.2 then
                    report "HATA: paket araligi" severity error;
                    errs := errs + 1;
                end if;
            end if;
            last_k := k;
            last_t := t;
        end loop;
        report "DATA_RDY -> veri okuma gecikmesi en fazla "
             & integer'image(lat_max / 40) & " us";
        if lat_max > 60 * 40 then
            report "HATA: gecikme" severity error;
            errs := errs + 1;
        end if;

        -- 3) DATA_RDY yok: bayrak bit2, 125 Hz -> 4 ornek = 32 ms
        int_on <= false;
        get(p);
        get(p);
        t := unsigned(p(2)) & unsigned(p(3));
        get(p);
        dt := real(to_integer(unsigned(p(2)) & unsigned(p(3)) - t)) / 40.0e3;
        report "DATA_RDY yok: bayrak " & to_hstring(p(1)(23 downto 16))
             & ", paket araligi " & integer'image(integer(dt)) & " ms";
        if p(1)(18) /= '1' or abs (dt - 32.0) > 0.5 then
            report "HATA: polled" severity error;
            errs := errs + 1;
        end if;

        -- 4) sensor yok: WHO_AM_I yanlis, yeniden acilis
        who     <= x"00";
        int_on  <= true;
        reset_n <= '0';
        wait for 1 us;
        reset_n <= '1';
        get(p);
        report "WHO_AM_I yanlis: bayrak " & to_hstring(p(1)(23 downto 16));
        if p(1)(16) /= '1' then
            report "HATA: WHO bayragi yok" severity error;
            errs := errs + 1;
        end if;

        if errs = 0 then
            report "imu_port_sim: GECTI";
        else
            report "imu_port_sim: KALDI" severity failure;
        end if;
        run <= false;
        wait;
    end process;

end sim;
