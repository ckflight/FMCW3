----------------------------------------------------------------------------------
-- sd_card_sim.vhd : sd_card testbench (SD-1 baslatma + SD-3 kayit)
--
-- Basit SD kart modeli: CMD hattindan komutu okur, CRC7'yi kontrol eder,
-- gercek kart gibi cevap verir (R1/R2/R3/R6/R7, CMD7'de DAT0 mesgul).
-- CMD25 (coklu blok yazma): DAT0..3'ten bloklari alir, her hattin CRC16'sini
-- kontrol eder, her blokta "010" + kisa mesgul doner. CMD12 ile durur.
-- Gelen veriyi kontrol eder: 0,1,2,... sayaci, sonra FFFFFFFF (doldurma).
--
-- Akis: 40 MHz'te her 20 saatte bir kelime (= 8 MB/s, radar gibi),
--       1000 kelime (~7.8 blok), sonra akis durur.
-- Beklenen: "blok 0..6 tamam", 7. blokta doldurma, CMD12,
--           "sd_card_sim bitti: blok=8 veri_hatasi=0 ovf=0"
-- Calistir: run 2 ms
----------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sd_card_sim is
end sd_card_sim;

architecture sim of sd_card_sim is

    constant N_WORDS : integer := 1000;

    signal clk       : std_logic := '0';
    signal s_clk     : std_logic := '0';
    signal reset_n   : std_logic := '0';
    signal sd_clk    : std_logic;
    signal sd_cmd    : std_logic;
    signal sd_dat    : std_logic_vector(3 downto 0);
    signal init_done : std_logic;
    signal init_err  : std_logic;
    signal err_step  : std_logic_vector(3 downto 0);
    signal rca       : std_logic_vector(15 downto 0);
    signal writing   : std_logic;
    signal blk_cnt   : std_logic_vector(23 downto 0);
    signal ovf       : std_logic;
    signal card_det  : std_logic := '0';
    signal s_data    : std_logic_vector(31 downto 0) := (others => '0');
    signal s_wen     : std_logic := '0';

    -- model surucu
    signal m_oe   : std_logic := '0';
    signal m_out  : std_logic := '1';
    signal m_busy : std_logic := '0';
    signal m_doe  : std_logic := '0';
    signal m_dout : std_logic_vector(3 downto 0) := "1111";
    signal done   : boolean := false;
    signal n_blk  : integer := 0;      -- kartin aldigi blok
    signal n_bad  : integer := 0;      -- beklenmeyen kelime
    signal stopped : boolean := false; -- CMD12 geldi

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

    clk   <= not clk   after 5 ns    when not done;   -- 100 MHz
    s_clk <= not s_clk after 12.5 ns when not done;   -- 40 MHz

    -- pull-up'lar (kartta direncler var)
    sd_cmd <= 'H';
    sd_dat <= "HHHH";
    sd_cmd <= m_out when m_oe = '1' else 'Z';
    sd_dat(0) <= '0' when m_busy = '1' else 'Z';
    sd_dat    <= m_dout when m_doe = '1' else "ZZZZ";

    dut : entity work.sd_card
    generic map (DIV_ID => 16, DIV_TX => 4, WAIT_PWR => 200,
                 REC_SECTOR => 2048, IDLE_END => 20000)
    port map (
        clk => clk, reset_n => reset_n, card_det => card_det,
        s_clk => s_clk, s_data => s_data, s_wen => s_wen,
        sd_clk => sd_clk, sd_cmd => sd_cmd, sd_dat => sd_dat,
        init_done => init_done, init_err => init_err,
        err_step => err_step, rca => rca,
        writing => writing, blk_cnt => blk_cnt, ovf => ovf,
        dbg_state => open
    );

    reset_n <= '1' after 100 ns;

    ----------------------------------------------------------------
    -- radar akisi taklidi: kart hazir olunca 0,1,2,... sayaci
    ----------------------------------------------------------------
    stream : process
    begin
        wait until init_done = '1';
        for i in 0 to N_WORDS - 1 loop
            for k in 1 to 19 loop
                wait until rising_edge(s_clk);
            end loop;
            wait until rising_edge(s_clk);
            s_data <= std_logic_vector(to_unsigned(i, 32));
            s_wen  <= '1';
            wait until rising_edge(s_clk);
            s_wen  <= '0';
        end loop;
        wait;
    end process;

    ----------------------------------------------------------------
    -- kart modeli
    ----------------------------------------------------------------
    card : process
        variable rx    : std_logic_vector(47 downto 0);
        variable idx   : integer;
        variable arg   : std_logic_vector(31 downto 0);
        variable app   : boolean := false;
        variable tries : integer := 0;
        variable resp  : std_logic_vector(135 downto 0);
        variable rlen  : integer;
        variable hdr   : std_logic_vector(39 downto 0);
        type c4 is array (0 to 3) of std_logic_vector(15 downto 0);
        variable cr    : c4;
        variable rc    : std_logic_vector(3 downto 0);
        variable bad   : boolean;
        variable wd    : std_logic_vector(31 downto 0);
        variable nexp  : integer := 0;    -- beklenen sayac
        variable pad   : boolean;
        variable got   : boolean;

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

        procedure r48(ri : integer; a : std_logic_vector(31 downto 0)) is
        begin
            hdr := "00" & std_logic_vector(to_unsigned(ri, 6)) & a;
            resp := (others => '0');
            resp(47 downto 0) := hdr & crc7(hdr) & '1';
            rlen := 48;
        end procedure;

        -- baslangic bitinden sonraki 47 biti oku, CRC kontrol
        procedure get_cmd is
        begin
            rx := (others => '0');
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
        end procedure;

        procedure respond is
        begin
            for i in 1 to 4 loop
                wait until falling_edge(sd_clk);
            end loop;
            send_bits(rlen);
        end procedure;

        -- bir blok al (baslangic biti alindi), veriyi kontrol et
        procedure get_block is
        begin
            cr := (others => (others => '0'));
            for n in 0 to 1023 loop
                wait until rising_edge(sd_clk);
                rc := to_x01(sd_dat);
                for i in 0 to 3 loop
                    cr(i) := crc16(cr(i), rc(i));
                end loop;
                wd := wd(27 downto 0) & rc;
                if n mod 8 = 7 then
                    if wd = x"FFFFFFFF" and nexp >= N_WORDS then
                        pad := true;
                    elsif wd /= std_logic_vector(to_unsigned(nexp, 32)) then
                        n_bad <= n_bad + 1;
                        report "KART: beklenen " & integer'image(nexp)
                               & " gelen " & hex(wd) severity error;
                    end if;
                    nexp := nexp + 1;
                end if;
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
                report "KART: blok " & integer'image(n_blk)
                       & " CRC HATALI" severity error;
            elsif pad then
                report "KART: blok " & integer'image(n_blk)
                       & " tamam (sonu doldurma FF)";
            else
                report "KART: blok " & integer'image(n_blk) & " tamam";
            end if;
            n_blk <= n_blk + 1;
            -- CRC durumu 0 010 1, sonra 10 saat mesgul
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
            for i in 1 to 10 loop
                wait until rising_edge(sd_clk);
            end loop;
            m_busy <= '0';
        end procedure;

    begin
        loop
            wait until rising_edge(sd_clk);
            exit when to_x01(sd_cmd) = '0';
        end loop;
        get_cmd;
        if app then
            report "KART: ACMD" & integer'image(idx) & " arg=" & hex(arg);
        else
            report "KART: CMD" & integer'image(idx) & " arg=" & hex(arg);
        end if;

        rlen := 0;
        if app and idx = 41 then
            tries := tries + 1;
            resp := (others => '0');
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
            r48(8, arg);
        elsif idx = 55 then
            r48(55, x"00000120");
        elsif idx = 2 then
            resp := (others => '1');
            resp(135 downto 128) := "00111111";
            rlen := 136;
        elsif idx = 3 then
            r48(3, x"12340500");
        elsif idx = 7 or idx = 25 or idx = 12 then
            r48(idx, x"00000900");
        end if;
        app := (idx = 55);

        if rlen > 0 then
            respond;
            if idx = 7 or idx = 12 then
                -- R1b: kisa mesgul
                m_busy <= '1';
                for i in 1 to 20 loop
                    wait until rising_edge(sd_clk);
                end loop;
                m_busy <= '0';
                if idx = 12 then
                    stopped <= true;
                end if;
            end if;
            -- CMD25: bloklari al, CMD12 gelince dur
            if idx = 25 then
                pad := false;
                loop
                    wait until rising_edge(sd_clk);
                    if to_x01(sd_dat(0)) = '0' then
                        get_block;
                    elsif to_x01(sd_cmd) = '0' then
                        get_cmd;
                        report "KART: CMD" & integer'image(idx)
                               & " (coklu yazma sonu)";
                        r48(12, x"00000900");
                        respond;
                        m_busy <= '1';
                        for i in 1 to 20 loop
                            wait until rising_edge(sd_clk);
                        end loop;
                        m_busy  <= '0';
                        stopped <= true;
                        exit;
                    end if;
                end loop;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- sonuc
    ----------------------------------------------------------------
    check : process
    begin
        wait until stopped or init_err = '1' for 4 ms;
        wait for 20 us;
        report "sd_card_sim bitti: blok=" & integer'image(n_blk)
               & " fpga_blk=" & integer'image(to_integer(unsigned(blk_cnt)))
               & " veri_hatasi=" & integer'image(n_bad)
               & " ovf=" & std_logic'image(ovf)
               & " writing=" & std_logic'image(writing)
               & " init_err=" & std_logic'image(init_err);
        done <= true;
        wait;
    end process;

end sim;
