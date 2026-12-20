----------------------------------------------------------------------------------
-- sd_card_sim.vhd : sd_card testbench (SD-4: ayar + segmentli kayit)
--
-- Kart modeli: CMD hattini okur (CRC7 kontrol), cevap verir, CMD17 ile
-- bellekten blok gonderir (CRC16'li), CMD25 ile gelen bloklari CRC16
-- kontrol ederek bellege yazar, CMD12 ile durur. Bellek kucuk: 256 sektor.
-- Sim icin kucuk yerlesim: CFG_SECTOR=8, REC_SECTOR=16, SEG_BLOCKS=8
-- (her segment = 1 baslik + 7 veri blogu), kartta 20 segment.
--
-- Senaryo (her "guc" = reset):
--   A) Kart hazirlanmamis: akis var ama karta hicbir sey yazilmamali.
--   B) Ayar sektoru yazildi, guc ver, SD modu: 2600 kelime (~21 blok,
--      3+ segment), akis durur -> son blok FF dolgulu + END + CMD12.
--   C) Guc kes / ver: tarama B'yi atlamali, oturum 2, 200 kelime.
--   D) Kayit acikken guc kesilir (END yok), guc ver: oturum 3, D'nin
--      yarim segmentinden sonraki segmentten baslar, 300 kelime.
--   F) SD modunda kayit acikken PC baglanir (sd_mode 0): kayit kapanir;
--      ayarda "USB modunda da kaydet" yok, sonrasi yazilmaz.
--   H) ayar degisir: ayni oturumda kayit 0 ve kayit 1 (yeni paketle).
--   Sonra bellek Radar Studio okuyucusu gibi taranir ve kontrol edilir.
-- Beklenen son satir:
--   "SONUC: GECTI" (kayit=7 veri_hatasi=0 crc_hatasi=0, A=0 blok)
-- Calistir: run 20 ms (bitince durur)
----------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sd_card_sim is
end sd_card_sim;

architecture sim of sd_card_sim is

    constant CFG_S  : integer := 8;
    constant REC_S  : integer := 16;
    constant SEG    : integer := 8;
    constant NSEG   : integer := 20;
    constant NSEC   : integer := 256;

    subtype byte_t is integer range 0 to 255;
    type blk_t is array (0 to 511) of byte_t;
    type mem_t is array (0 to NSEC - 1) of blk_t;

    signal clk       : std_logic := '0';
    signal s_clk     : std_logic := '0';
    signal reset_n   : std_logic := '0';
    signal sd_clk    : std_logic;
    signal sd_cmd    : std_logic;
    signal sd_dat    : std_logic_vector(3 downto 0);
    signal init_err  : std_logic;
    signal err_step  : std_logic_vector(3 downto 0);
    signal writing   : std_logic;
    signal blk_cnt   : std_logic_vector(23 downto 0);
    signal ovf       : std_logic;
    signal dbg       : std_logic_vector(4 downto 0);
    signal card_det  : std_logic := '0';
    signal s_data    : std_logic_vector(31 downto 0) := (others => '0');
    signal s_wen     : std_logic := '0';
    signal sd_mode   : std_logic := '0';
    signal rec_new_t : std_logic := '0';
    signal cfg_used  : std_logic_vector(191 downto 0) := (others => '0');
    signal cfg_valid : std_logic;
    signal cfg_pkt   : std_logic_vector(191 downto 0);
    signal cfg_flags : std_logic_vector(7 downto 0);

    -- model
    signal m_oe   : std_logic := '0';
    signal m_out  : std_logic := '1';
    signal m_busy : std_logic := '0';
    signal m_doe  : std_logic := '0';
    signal m_dout : std_logic_vector(3 downto 0) := "1111";
    signal done   : boolean := false;
    signal mem    : mem_t := (others => (others => 0));
    signal cfg_b  : blk_t := (others => 0);  -- ayar sektoru (main yazar)
    signal n_wr   : integer := 0;      -- karta yazilan blok (toplam)
    signal n_crc  : integer := 0;      -- CRC hatali blok

    constant READY : std_logic_vector(4 downto 0) := "10011"; -- 0x13
    constant WNEXT : std_logic_vector(4 downto 0) := "10101"; -- 0x15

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

    -- bloktan big-endian 32 bit
    function be32(b : blk_t; o : integer) return integer is
    begin
        return ((b(o) * 256 + b(o + 1)) * 256 + b(o + 2)) * 256 + b(o + 3);
    end function;

    function is_magic(b : blk_t; m : string) return boolean is
    begin
        for i in 0 to 7 loop
            if b(i) /= character'pos(m(i + 1)) then
                return false;
            end if;
        end loop;
        return true;
    end function;

    -- test paketi: '=' '=' sonra 22 bayt desen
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

    clk   <= not clk   after 5 ns    when not done;   -- 100 MHz
    s_clk <= not s_clk after 12.5 ns when not done;   -- 40 MHz

    sd_cmd <= 'H';
    sd_dat <= "HHHH";
    sd_cmd <= m_out when m_oe = '1' else 'Z';
    sd_dat(0) <= '0' when m_busy = '1' else 'Z';
    sd_dat    <= m_dout when m_doe = '1' else "ZZZZ";

    dut : entity work.sd_card
    generic map (DIV_ID => 16, DIV_TX => 4, WAIT_PWR => 200,
                 CFG_SECTOR => CFG_S, REC_SECTOR => REC_S,
                 SEG_BLOCKS => SEG, IDLE_END => 20000)
    port map (
        clk => clk, reset_n => reset_n, card_det => card_det,
        s_clk => s_clk, s_data => s_data, s_wen => s_wen,
        sd_mode => sd_mode, rec_new_t => rec_new_t, cfg_used => cfg_used,
        cfg_valid => cfg_valid, cfg_pkt => cfg_pkt, cfg_flags => cfg_flags,
        sd_clk => sd_clk, sd_cmd => sd_cmd, sd_dat => sd_dat,
        init_err => init_err, err_step => err_step,
        writing => writing, blk_cnt => blk_cnt, ovf => ovf,
        dbg_state => dbg
    );

    ----------------------------------------------------------------
    -- senaryo
    ----------------------------------------------------------------
    main : process

        -- n kelime akis (~8 MB/s), deger = base + i
        procedure stream(base : integer; n : integer) is
        begin
            for i in 0 to n - 1 loop
                for k in 1 to 19 loop
                    wait until rising_edge(s_clk);
                end loop;
                s_data <= std_logic_vector(to_unsigned(base + i, 32));
                s_wen  <= '1';
                wait until rising_edge(s_clk);
                s_wen  <= '0';
            end loop;
        end procedure;

        procedure power_on is
        begin
            reset_n <= '0';
            wait for 200 ns;
            reset_n <= '1';
            wait until dbg = READY or init_err = '1' for 3 ms;
            assert init_err = '0'
                report "kart hatasi, adim " & integer'image(
                       to_integer(unsigned(err_step))) severity failure;
        end procedure;

        -- yeni ayar (config_done yukseldi gibi)
        procedure new_cfg(base : integer) is
        begin
            cfg_used  <= pkt(base);
            rec_new_t <= not rec_new_t;
            wait for 1 us;
        end procedure;

        procedure wait_closed is
        begin
            wait until writing = '0' for 5 ms;
            wait for 20 us;
        end procedure;

        variable b    : blk_t;
        variable w0   : integer;
        constant MC   : string(1 to 8) := "CKRADAR1";

    begin
        -- A) hazirlanmamis kart
        power_on;
        assert cfg_valid = '0' report "A: ayar gecersiz olmali"
            severity error;
        sd_mode <= '1';
        new_cfg(16#10#);
        stream(16#0A000000#, 300);
        wait for 200 us;
        report "A: karta yazilan blok = " & integer'image(n_wr);
        w0 := n_wr;

        -- B) ayar sektoru: CKRADAR1, paket, bayrak 0, kimlik, 20 segment
        b := (others => 0);
        for i in 0 to 7 loop
            b(i) := character'pos(MC(i + 1));
        end loop;
        for i in 0 to 23 loop
            b(8 + i) := to_integer(unsigned(
                pkt(16#20#)(191 - 8 * i downto 184 - 8 * i)));
        end loop;
        b(36) := 16#A5#; b(37) := 16#5A#; b(38) := 0; b(39) := 1;
        b(43) := NSEG;
        cfg_b <= b;
        wait for 1 us;
        power_on;
        assert cfg_valid = '1' report "B: ayar okunmali" severity error;
        assert cfg_pkt = pkt(16#20#) report "B: paket yanlis"
            severity error;
        new_cfg(16#20#);
        stream(16#0B000000#, 2600);
        wait_closed;

        -- C) yeniden guc: tarama, oturum 2
        power_on;
        new_cfg(16#30#);
        stream(16#0C000000#, 200);
        wait_closed;

        -- D) kayit acikken guc kesilir
        power_on;
        new_cfg(16#40#);
        stream(16#0D000000#, 1500);
        -- blok arasinda (veri kaydi acik, END yazilmadan)
        if dbg /= WNEXT then
            wait until dbg = WNEXT;
        end if;
        reset_n <= '0';
        wait for 1 us;

        -- E) guc ver: oturum 3, yarim segmentten sonra
        power_on;
        new_cfg(16#50#);
        stream(16#0E000000#, 300);
        wait_closed;

        -- F) SD modunda kayit, PC baglanir (sd_mode 0): kayit kapanmali.
        --    Ayarda "USB modunda da kaydet" yok: sonrasi yazilmamali.
        power_on;
        new_cfg(16#60#);
        stream(16#0F000000#, 300);
        sd_mode <= '0';
        stream(16#0F100000#, 100);
        wait_closed;
        w0 := n_wr;
        new_cfg(16#61#);
        stream(16#0F200000#, 300);
        wait for 300 us;
        assert n_wr = w0 report "F: USB modunda yazilmamali"
            severity error;

        -- H) ayar degisir (akis kisa durur): ayni oturumda kayit 0 ve 1
        power_on;
        sd_mode <= '1';
        new_cfg(16#70#);
        stream(16#07000000#, 400);
        wait for 50 us;
        new_cfg(16#71#);
        stream(16#07100000#, 400);
        wait_closed;

        -- bellek taramasi (Radar Studio okuyucusu gibi)
        wait for 1 us;
        done <= true;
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
        variable have  : boolean := false;   -- onceden okunmus komut
        variable blk   : blk_t;
        variable sec   : integer;
        variable nb    : integer;
        variable byt   : integer;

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

        -- CMD17: bellekten bir blok gonder
        procedure send_block(s : integer) is
            variable nib : std_logic_vector(3 downto 0);
        begin
            if s = CFG_S then
                blk := cfg_b;
            else
                blk := mem(s);
            end if;
            cr := (others => (others => '0'));
            wait until falling_edge(sd_clk);
            wait until falling_edge(sd_clk);
            m_doe  <= '1';
            m_dout <= "0000";                   -- baslangic biti
            for n in 0 to 1023 loop
                wait until falling_edge(sd_clk);
                byt := blk(n / 2);
                if n mod 2 = 0 then
                    nib := std_logic_vector(to_unsigned(byt / 16, 4));
                else
                    nib := std_logic_vector(to_unsigned(byt mod 16, 4));
                end if;
                m_dout <= nib;
                for i in 0 to 3 loop
                    cr(i) := crc16(cr(i), nib(i));
                end loop;
            end loop;
            for k in 15 downto 0 loop
                wait until falling_edge(sd_clk);
                for i in 0 to 3 loop
                    m_dout(i) <= cr(i)(k);
                end loop;
            end loop;
            wait until falling_edge(sd_clk);
            m_dout <= "1111";                   -- bitis biti
            wait until falling_edge(sd_clk);
            m_doe  <= '0';
        end procedure;

        -- CMD25: bir blok al (baslangic biti alindi), bellege yaz
        procedure get_block is
        begin
            cr := (others => (others => '0'));
            for n in 0 to 1023 loop
                wait until rising_edge(sd_clk);
                rc := to_x01(sd_dat);
                for i in 0 to 3 loop
                    cr(i) := crc16(cr(i), rc(i));
                end loop;
                if n mod 2 = 0 then
                    byt := to_integer(unsigned(rc)) * 16;
                else
                    byt := byt + to_integer(unsigned(rc));
                    blk(n / 2) := byt;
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
                n_crc <= n_crc + 1;
                report "KART: sektor " & integer'image(sec)
                       & " CRC HATALI" severity error;
            else
                mem(sec) <= blk;
                n_wr     <= n_wr + 1;
                sec      := sec + 1;
            end if;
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
        if not have then
            loop
                wait until rising_edge(sd_clk);
                exit when to_x01(sd_cmd) = '0';
            end loop;
            get_cmd;
        end if;
        have := false;

        rlen := 0;
        if idx = 0 then
            tries := 0;
            app   := false;
        end if;
        if app and idx = 41 then
            tries := tries + 1;
            resp := (others => '0');
            if tries < 3 then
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
        elsif idx = 7 or idx = 12 or idx = 17 or idx = 25 then
            r48(idx, x"00000900");
        end if;
        app := (idx = 55);

        if rlen > 0 then
            respond;
            if idx = 7 or idx = 12 then
                m_busy <= '1';
                for i in 1 to 20 loop
                    wait until rising_edge(sd_clk);
                end loop;
                m_busy <= '0';
            elsif idx = 17 then
                send_block(to_integer(unsigned(arg)));
            elsif idx = 25 then
                -- bloklari al; CMD12 ile dur. Baska komut gelirse
                -- (guc kesildi, yeniden tanima) onu isle.
                sec := to_integer(unsigned(arg));
                loop
                    wait until rising_edge(sd_clk);
                    if to_x01(sd_dat(0)) = '0' then
                        get_block;
                    elsif to_x01(sd_cmd) = '0' then
                        get_cmd;
                        if idx = 12 then
                            r48(12, x"00000900");
                            respond;
                            m_busy <= '1';
                            for i in 1 to 20 loop
                                wait until rising_edge(sd_clk);
                            end loop;
                            m_busy <= '0';
                        else
                            have := true;
                        end if;
                        exit;
                    end if;
                end loop;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- sonuc: bellegi okuyucu gibi tara
    --   segment baslarini sirayla oku (ayni kimlik, oturum azalmaz),
    --   her kaydin verisini sayac olarak kontrol et.
    ----------------------------------------------------------------
    check : process
        variable b      : blk_t;
        variable s      : integer;
        variable sess   : integer;
        variable lsess  : integer := 0;
        variable rec    : integer;
        variable key    : integer := -1;    -- sess*1000+rec
        variable nrec   : integer := 0;
        variable nerr   : integer := 0;
        variable expv   : integer;          -- beklenen sonraki kelime
        variable first  : boolean;
        variable w      : integer;
        variable ended  : boolean;
        variable dblk   : integer;
        variable last_d : integer;

        -- ust 4 bit (kayit harfi) ve sayac
        function hi(v : integer) return integer is
        begin
            return (v / 16#1000000#) mod 256;
        end function;

    begin
        wait until done;
        for k in 0 to NSEG - 1 loop
            s := REC_S + k * SEG;
            b := mem(s);
            exit when not (is_magic(b, "CKSEG001")
                           or is_magic(b, "CKRECEND"));
            exit when b(8) /= 16#A5# or b(9) /= 16#5A#;
            sess := be32(b, 12);
            exit when sess < lsess;
            lsess := sess;
            rec := be32(b, 16);
            if is_magic(b, "CKSEG001") then
                if sess * 1000 + rec /= key then
                    key   := sess * 1000 + rec;
                    nrec  := nrec + 1;
                    first := true;
                    dblk  := 0;
                    report "KAYIT: oturum " & integer'image(sess)
                           & " kayit " & integer'image(rec)
                           & " segment " & integer'image(k)
                           & " mod " & integer'image(b(24))
                           & " paket[2]=" & integer'image(b(30));
                end if;
                -- veri bloklari (END'e ya da segment sonuna kadar)
                ended := false;
                for j in 1 to SEG - 1 loop
                    b := mem(s + j);
                    if is_magic(b, "CKRECEND") then
                        report "  END: veri blogu=" & integer'image(
                               be32(b, 52)) & " sayilan="
                               & integer'image(dblk);
                        if be32(b, 52) /= dblk then
                            nerr := nerr + 1;
                        end if;
                        ended := true;
                        exit;
                    end if;
                    -- hic yazilmamis blok (0): guc kesilmis kayit sonu
                    if b(0) = 0 and b(1) = 0 and b(2) = 0 and b(3) = 0
                       and b(4) = 0 and b(5) = 0 and b(510) = 0
                       and b(511) = 0 then
                        report "  (END yok: guc kesilmis, veri blogu="
                               & integer'image(dblk) & ")";
                        exit;
                    end if;
                    dblk := dblk + 1;
                    for q in 0 to 127 loop
                        if b(4 * q) = 255 and b(4 * q + 1) = 255
                           and b(4 * q + 2) = 255 and b(4 * q + 3) = 255 then
                            w := 0;                     -- FF dolgu
                        else
                            w := be32(b, 4 * q);
                        end if;
                        if b(4 * q) = 255 and b(4 * q + 1) = 255
                           and b(4 * q + 2) = 255 and b(4 * q + 3) = 255 then
                            null;
                        elsif first then
                            expv  := w;
                            first := false;
                            report "  ilk kelime "
                                   & integer'image(hi(w)) & ":"
                                   & integer'image(w mod 16#1000000#);
                            expv := expv + 1;
                        elsif w /= expv then
                            nerr := nerr + 1;
                            report "  VERI HATASI sektor "
                                   & integer'image(s + j) severity error;
                            expv := w + 1;
                        else
                            expv := expv + 1;
                        end if;
                    end loop;
                end loop;
            else
                report "  END (segment basinda): veri blogu="
                       & integer'image(be32(b, 52)) & " sayilan="
                       & integer'image(dblk);
                if be32(b, 52) /= dblk then
                    nerr := nerr + 1;
                end if;
            end if;
        end loop;
        report "SONUC: kayit=" & integer'image(nrec)
               & " veri_hatasi=" & integer'image(nerr)
               & " crc_hatasi=" & integer'image(n_crc)
               & " ovf=" & std_logic'image(ovf);
        if nrec = 7 and nerr = 0 and n_crc = 0 then
            report "SONUC: GECTI";
        else
            report "SONUC: KALDI" severity error;
        end if;
        wait;
    end process;

end sim;
