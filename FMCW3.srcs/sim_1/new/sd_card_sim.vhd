----------------------------------------------------------------------------------
-- sd_card_sim.vhd : sd_card testbench (SD-1 baslatma + SD-2 yaz/oku)
--
-- Basit SD kart modeli: CMD hattindan komutu okur, CRC7'yi kontrol eder,
-- gercek kart gibi cevap verir (R1/R2/R3/R6/R7, CMD7'de DAT0 mesgul).
-- ACMD41 ilk 3 denemede "mesgul" der, 4.'de hazir olur.
-- CMD24: DAT0..3'ten 512 bayt alir, her hattin CRC16'sini kontrol eder,
--        "010" (kabul) + 40 saat mesgul doner, veriyi saklar.
-- CMD17: sakladigi 512 bayti CRC16'larla geri gonderir.
-- Beklenen: komut sirasi, "KART: blok yazildi, CRC tamam",
--           sonunda "test_done=1 test_ok=1 err_cnt=0000 crc_stat=010".
-- Calistir: run 1 ms
----------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sd_card_sim is
end sd_card_sim;

architecture sim of sd_card_sim is

    signal clk       : std_logic := '0';
    signal reset_n   : std_logic := '0';
    signal sd_clk    : std_logic;
    signal sd_cmd    : std_logic;
    signal sd_dat    : std_logic_vector(3 downto 0);
    signal init_done : std_logic;
    signal init_err  : std_logic;
    signal err_step  : std_logic_vector(3 downto 0);
    signal rca       : std_logic_vector(15 downto 0);
    signal test_done : std_logic;
    signal test_ok   : std_logic;
    signal err_cnt   : std_logic_vector(15 downto 0);
    signal crc_stat  : std_logic_vector(2 downto 0);
    signal card_det  : std_logic := '0';

    -- model surucu
    signal m_oe   : std_logic := '0';
    signal m_out  : std_logic := '1';
    signal m_busy : std_logic := '0';
    signal m_doe  : std_logic := '0';
    signal m_dout : std_logic_vector(3 downto 0) := "1111";
    signal done   : boolean := false;

    function crc7(d : std_logic_vector) return std_logic_vector is
        variable c  : std_logic_vector(6 downto 0) := (others => '0');
        variable fb : std_logic;
    begin
        for i in d'range loop
            fb := d(i) xor c(6);
            c  := c(5 downto 0) & '0';
            if fb = '1' then
                c := c xor "0001001";
            end if;
        end loop;
        return c;
    end function;

    function crc16(c : std_logic_vector(15 downto 0); d : std_logic)
        return std_logic_vector is
        variable r : std_logic_vector(15 downto 0);
    begin
        r := c(14 downto 0) & '0';
        if (c(15) xor d) = '1' then
            r := r xor x"1021";
        end if;
        return r;
    end function;

    type mem_t is array (0 to 1023) of std_logic_vector(3 downto 0);

    function hex(v : std_logic_vector) return string is
        constant h : string(1 to 16) := "0123456789ABCDEF";
        variable s : string(1 to v'length / 4);
        variable n : integer;
    begin
        for i in 0 to v'length / 4 - 1 loop
            n := to_integer(unsigned(v(v'left - 4 * i downto
                                      v'left - 4 * i - 3)));
            s(i + 1) := h(n + 1);
        end loop;
        return s;
    end function;

begin

    clk <= not clk after 5 ns when not done;   -- 100 MHz

    -- pull-up'lar (kartta direncler var)
    sd_cmd <= 'H';
    sd_dat <= "HHHH";
    sd_cmd <= m_out when m_oe = '1' else 'Z';
    sd_dat(0) <= '0' when m_busy = '1' else 'Z';
    sd_dat    <= m_dout when m_doe = '1' else "ZZZZ";

    dut : entity work.sd_card
    generic map (DIV_ID => 16, DIV_TX => 4, WAIT_PWR => 200,
                 TEST_SECTOR => 100)
    port map (
        clk => clk, reset_n => reset_n, card_det => card_det,
        sd_clk => sd_clk, sd_cmd => sd_cmd, sd_dat => sd_dat,
        init_done => init_done, init_err => init_err,
        err_step => err_step, rca => rca,
        test_done => test_done, test_ok => test_ok,
        err_cnt => err_cnt, crc_stat => crc_stat, dbg_state => open
    );

    reset_n <= '1' after 100 ns;

    ----------------------------------------------------------------
    -- kart modeli
    ----------------------------------------------------------------
    card : process
        variable rx     : std_logic_vector(47 downto 0);
        variable idx    : integer;
        variable arg    : std_logic_vector(31 downto 0);
        variable app    : boolean := false;
        variable tries  : integer := 0;
        variable resp   : std_logic_vector(135 downto 0);
        variable rlen   : integer;
        variable hdr   : std_logic_vector(39 downto 0);
        variable mem   : mem_t;
        type c4 is array (0 to 3) of std_logic_vector(15 downto 0);
        variable cr    : c4;
        variable rc    : std_logic_vector(3 downto 0);
        variable bad   : boolean;
        variable b8    : std_logic_vector(7 downto 0);

        -- dusen kenarda bit sur
        procedure send_bits(n : integer) is
        begin
            for i in n - 1 downto 0 loop
                wait until falling_edge(sd_clk);
                m_oe  <= '1';
                m_out <= resp(i);
            end loop;
            wait until falling_edge(sd_clk);
            m_oe <= '0';
        end procedure;

        -- 48 bitlik cevap: 0 0 idx arg crc7 1
        procedure r48(ri : integer; a : std_logic_vector(31 downto 0)) is
        begin
            hdr := "00" & std_logic_vector(to_unsigned(ri, 6)) & a;
            resp := (others => '0');
            resp(47 downto 0) := hdr & crc7(hdr) & '1';
            rlen := 48;
        end procedure;

    begin
        -- baslangic biti (0) bekle
        loop
            wait until rising_edge(sd_clk);
            exit when to_x01(sd_cmd) = '0';
        end loop;
        rx := (others => '0');
        rx(47) := '0';
        for i in 46 downto 0 loop
            wait until rising_edge(sd_clk);
            rx(i) := to_x01(sd_cmd);
        end loop;
        idx := to_integer(unsigned(rx(45 downto 40)));
        arg := rx(39 downto 8);
        if crc7(rx(47 downto 8)) /= rx(7 downto 1) then
            report "KART: CMD" & integer'image(idx) & " CRC HATALI"
                severity error;
        end if;
        if app then
            report "KART: ACMD" & integer'image(idx) & " arg=" & hex(arg);
        else
            report "KART: CMD" & integer'image(idx) & " arg=" & hex(arg);
        end if;

        rlen := 0;
        if app and idx = 41 then
            tries := tries + 1;
            resp := (others => '0');
            -- R3: CRC alani 1111111, ilk 3 denemede bit31=0 (mesgul)
            if tries < 4 then
                resp(47 downto 0) := "00111111" & x"40FF8000"
                                     & "1111111" & '1';
            else
                resp(47 downto 0) := "00111111" & x"C0FF8000"
                                     & "1111111" & '1';
            end if;
            rlen := 48;
        elsif app and idx = 6 then
            r48(6, x"00000920");
        elsif idx = 8 then
            r48(8, arg);                       -- R7: eko
        elsif idx = 55 then
            r48(55, x"00000120");
        elsif idx = 2 then
            resp := (others => '1');
            resp(135 downto 128) := "00111111";  -- R2 (CID)
            rlen := 136;
        elsif idx = 3 then
            r48(3, x"12340500");               -- R6: RCA=1234
        elsif idx = 7 then
            r48(7, x"00000700");
        elsif idx = 24 or idx = 17 then
            r48(idx, x"00000900");
        end if;
        app := (idx = 55);

        if rlen > 0 then
            -- Ncr: 4 saat bekle, sonra cevapla
            for i in 1 to 4 loop
                wait until falling_edge(sd_clk);
            end loop;
            send_bits(rlen);
            -- CMD24: host'tan blok al
            if idx = 24 then
                loop
                    wait until rising_edge(sd_clk);
                    exit when to_x01(sd_dat(0)) = '0';
                end loop;
                cr := (others => (others => '0'));
                for n in 0 to 1023 loop
                    wait until rising_edge(sd_clk);
                    mem(n) := to_x01(sd_dat);
                    for i in 0 to 3 loop
                        cr(i) := crc16(cr(i), mem(n)(i));
                    end loop;
                end loop;
                bad := false;
                for k in 15 downto 0 loop
                    wait until rising_edge(sd_clk);
                    rc := to_x01(sd_dat);
                    for i in 0 to 3 loop
                        if rc(i) /= cr(i)(k) then
                            bad := true;
                        end if;
                    end loop;
                end loop;
                wait until rising_edge(sd_clk);      -- bitis biti
                if bad then
                    report "KART: blok CRC HATALI" severity error;
                else
                    b8 := mem(0) & mem(1);
                    report "KART: blok yazildi, CRC tamam, ilk bayt="
                           & hex(b8);
                end if;
                -- CRC durumu: 0 010 1 (DAT0), sonra 40 saat mesgul
                wait until falling_edge(sd_clk);
                wait until falling_edge(sd_clk);
                for b in 0 to 4 loop
                    wait until falling_edge(sd_clk);
                    m_doe <= '1';
                    case b is
                        when 0      => m_dout <= "1110";
                        when 1      => m_dout <= "1110";
                        when 2      => m_dout <= "1111";
                        when 3      => m_dout <= "1110";
                        when others => m_dout <= "1111";
                    end case;
                end loop;
                wait until falling_edge(sd_clk);
                m_doe  <= '0';
                m_busy <= '1';
                for i in 1 to 40 loop
                    wait until rising_edge(sd_clk);
                end loop;
                m_busy <= '0';
            end if;
            -- CMD17: saklanan blogu gonder
            if idx = 17 then
                for i in 1 to 6 loop
                    wait until falling_edge(sd_clk);
                end loop;
                m_doe  <= '1';
                m_dout <= "0000";                    -- baslangic
                cr := (others => (others => '0'));
                for n in 0 to 1023 loop
                    wait until falling_edge(sd_clk);
                    m_dout <= mem(n);
                    for i in 0 to 3 loop
                        cr(i) := crc16(cr(i), mem(n)(i));
                    end loop;
                end loop;
                for k in 15 downto 0 loop
                    wait until falling_edge(sd_clk);
                    for i in 0 to 3 loop
                        m_dout(i) <= cr(i)(k);
                    end loop;
                end loop;
                wait until falling_edge(sd_clk);
                m_dout <= "1111";
                wait until falling_edge(sd_clk);
                m_doe <= '0';
            end if;
            -- CMD7 (R1b): 20 saat DAT0 dusuk
            if idx = 7 then
                m_busy <= '1';
                for i in 1 to 20 loop
                    wait until rising_edge(sd_clk);
                end loop;
                m_busy <= '0';
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- sonuc
    ----------------------------------------------------------------
    check : process
    begin
        wait until test_done = '1' or init_err = '1' for 3 ms;
        if test_done = '1' then
            report "sd_card_sim bitti: init_done=" & std_logic'image(init_done)
                   & " rca=" & hex(rca)
                   & " test_done=1 test_ok=" & std_logic'image(test_ok)
                   & " err_cnt=" & hex(err_cnt)
                   & " crc_stat=" & std_logic'image(crc_stat(2))
                   & std_logic'image(crc_stat(1))
                   & std_logic'image(crc_stat(0));
        elsif init_err = '1' then
            report "sd_card_sim HATA: adim=" & hex(err_step)
                severity error;
        else
            report "sd_card_sim ZAMAN ASIMI" severity error;
        end if;
        done <= true;
        wait;
    end process;

end sim;
