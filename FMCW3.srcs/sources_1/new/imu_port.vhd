--------------------------------------------------------------------
-- imu_port: ICM-20602 (6 eksen) SPI okuyucu
--
-- SPI mod 3 (SCLK bosta 1), 5 MHz. Acilista (MicroBlaze karismaz):
--   cihaz reset, PLL saat, I2C kapali, +-2000 dps (FPV gibi), +-8 g,
--   DLPF ~41 Hz, 250 Hz ornekleme, data-ready durumu (latch,
--   okununca temizlenir). WHO_AM_I (0x12) kontrol edilir.
-- INT pini yok (4 tel): 50 us'de bir INT_STATUS (0x3A) okunur,
-- DATA_RDY gorulunce zaman yakalanir ve 0x3B'den 14 bayt okunur
-- (ivme, sicaklik, gyro). Hic gelmezse ODR/2'de kendisi okur.
--
-- 4 ornek bir sensor paketinde (gps_port ile ayni bicim):
--   kelime 0 : CACACACA
--   kelime 1 : 03 | bayrak | 01 (ICM-20602) | 30 (48 bayt veri)
--              bayrak bit0 WHO_AM_I yanlis (sensor yok),
--                     bit1 ornek dustu, bit2 DATA_RDY gelmedi,
--                     bit4..3 gyro olcegi (FS_SEL: 250 << n dps),
--                     bit6..5 ivme olcegi (2 << n g),
--                     bit7 = 1: olcek bitleri gecerli
--   kelime 2-3 : ilk ornegin zamani (40 MHz timebase)
--   kelime 4+  : ornek basina gx gy gz ax ay az (int16, MSB once)
--                gyro 16.4 LSB/(deg/s), ivme 4096 LSB/g
--------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity imu_port is
    generic (
        CLK_HZ  : integer := 40_000_000;
        SPI_HZ  : integer := 5_000_000;
        BOOT_MS : integer := 100;
        ODR_HZ  : integer := 250       -- SMPLRT_DIV ile ayni olmali
    );
    port (
        clk       : in  std_logic;
        reset_n   : in  std_logic;

        sclk      : out std_logic;
        mosi      : out std_logic;
        miso      : in  std_logic;
        cs_n      : out std_logic;

        timebase  : in  std_logic_vector(63 downto 0);

        -- control.vhd paket arayuzu (16 kelime)
        pkt_avail : out std_logic;
        pkt_len   : out std_logic_vector(4 downto 0);
        pkt_addr  : in  std_logic_vector(3 downto 0);
        pkt_word  : out std_logic_vector(31 downto 0);
        pkt_done  : in  std_logic;

        dbg       : out std_logic_vector(3 downto 0)
    );
end imu_port;

architecture rtl of imu_port is

    constant HALF     : integer := CLK_HZ / (2 * SPI_HZ);
    constant BOOT_CLK : integer := CLK_HZ / 1000 * BOOT_MS;
    constant T_MIN    : integer := CLK_HZ / ODR_HZ / 2;
    constant T_POLL   : integer := CLK_HZ / ODR_HZ * 2;
    -- INT_STATUS sorgu araligi: 50 us
    constant T_STAT   : integer := CLK_HZ / 20_000;
    constant MARK     : std_logic_vector(31 downto 0) := x"CACACACA";

    -- olcekler (register kodlari, pakete de yazilir)
    -- gyro: 0 +-250, 1 +-500, 2 +-1000, 3 +-2000 dps
    -- ivme: 0 +-2, 1 +-4, 2 +-8, 3 +-16 g
    constant GYRO_FS  : std_logic_vector(1 downto 0) := "11";
    constant ACC_FS   : std_logic_vector(1 downto 0) := "10";
    constant Z3       : std_logic_vector(2 downto 0) := "000";
    constant GYRO_REG : std_logic_vector(15 downto 0) :=
        x"1B" & Z3 & GYRO_FS & Z3;              -- GYRO_CONFIG
    constant ACC_REG  : std_logic_vector(15 downto 0) :=
        x"1C" & Z3 & ACC_FS & Z3;               -- ACCEL_CONFIG

    -- ayar: register & deger (reset'ten sonra sirayla)
    type cfg_t is array (natural range <>) of std_logic_vector(15 downto 0);
    constant CFG : cfg_t := (
        x"6B01",    -- PWR_MGMT_1: PLL saat, uyku yok
        x"7040",    -- I2C_IF: I2C kapali (sadece SPI)
        x"6C00",    -- PWR_MGMT_2: ivme + gyro acik
        x"1A03",    -- CONFIG: gyro DLPF ~41 Hz
        GYRO_REG,   -- GYRO_CONFIG: +-2000 dps
        ACC_REG,    -- ACCEL_CONFIG: +-8 g
        x"1D03",    -- ACCEL_CONFIG2: ivme DLPF ~45 Hz
        x"1903",    -- SMPLRT_DIV: 1 kHz / (1+3) = 250 Hz
        x"3730",    -- INT_PIN_CFG: latch, herhangi bir okumada
                    --   temizle (pin bagli degil, durum biti)
        x"3801"     -- INT_ENABLE: data-ready
    );

    -- SPI motoru: n bayt, ilk bayt adres (bit7 = oku)
    type b16_t is array (0 to 14) of std_logic_vector(7 downto 0);
    signal tx      : b16_t := (others => (others => '0'));
    signal rx      : b16_t := (others => (others => '0'));
    signal nbytes  : integer range 1 to 15 := 2;
    signal s_go    : std_logic := '0';
    signal s_busy  : std_logic := '0';
    signal hcnt    : integer range 0 to HALF := 0;
    signal bitn    : integer range 0 to 7 := 7;
    signal byten   : integer range 0 to 14 := 0;
    signal sh_in   : std_logic_vector(7 downto 0) := (others => '0');
    signal sclk_r  : std_logic := '1';
    signal cs_r    : std_logic := '1';
    signal mosi_r  : std_logic := '0';
    signal miso_s  : std_logic_vector(1 downto 0) := "00";
    type s_state_t is (S_IDLE, S_LEAD, S_LOW, S_HIGH, S_TAIL);
    signal s_state : s_state_t := S_IDLE;

    -- sira
    type m_state_t is (M_BOOT, M_RESET, M_RWAIT, M_WHO, M_CFG,
                       M_WAIT, M_STAT, M_READ, M_STORE);
    signal m_state : m_state_t := M_BOOT;
    signal tmr     : integer range 0 to BOOT_CLK := 0;
    signal ci      : integer range 0 to CFG'length := 0;
    signal issued  : std_logic := '0';
    signal since   : integer range 0 to T_POLL := 0;
    signal scnt    : integer range 0 to T_STAT := 0;
    signal t_ask   : std_logic_vector(63 downto 0) := (others => '0');
    signal polled  : std_logic := '0';
    signal who_bad : std_logic := '0';
    signal t_samp  : std_logic_vector(63 downto 0) := (others => '0');

    -- paket: doldurulan ve gonderilmeyi bekleyen
    type pkt_t is array (0 to 15) of std_logic_vector(31 downto 0);
    signal fill    : pkt_t := (others => (others => '0'));
    signal outp    : pkt_t := (others => (others => '0'));
    signal nfill   : integer range 0 to 4 := 0;
    signal f_flags : std_logic_vector(7 downto 0) := (others => '0');
    signal ready   : std_logic := '0';
    signal dropped : std_logic := '0';

begin

    sclk      <= sclk_r;
    mosi      <= mosi_r;
    cs_n      <= cs_r;
    pkt_avail <= ready;
    pkt_len   <= "10000";
    pkt_word  <= outp(to_integer(unsigned(pkt_addr)));
    -- durum numarasi (5 = bekle, 6 = INT_STATUS okuma)
    dbg       <= std_logic_vector(to_unsigned(m_state_t'pos(m_state), 4));

    ----------------------------------------------------------------
    -- SPI mod 3: dusen kenarda MOSI degisir, yukselende iki taraf
    -- okur. MISO yuksek yarinin sonunda (senkron sonrasi) alinir.
    ----------------------------------------------------------------
    spi : process(clk)
    begin
        if rising_edge(clk) then
            miso_s <= miso_s(0) & miso;
            if reset_n = '0' then
                s_state <= S_IDLE;
                s_busy  <= '0';
                cs_r    <= '1';
                sclk_r  <= '1';
            elsif s_state = S_IDLE then
                if s_go = '1' then
                    s_busy  <= '1';
                    cs_r    <= '0';
                    byten   <= 0;
                    bitn    <= 7;
                    hcnt    <= HALF - 1;
                    s_state <= S_LEAD;
                end if;
            elsif hcnt /= 0 then
                hcnt <= hcnt - 1;
            else
                hcnt <= HALF - 1;
                case s_state is
                    -- CS dustukten sonra yarim periyot bekle
                    when S_LEAD | S_HIGH =>
                        if s_state = S_HIGH then
                            sh_in <= sh_in(6 downto 0) & miso_s(1);
                            if bitn = 0 then
                                rx(byten) <= sh_in(6 downto 0)
                                             & miso_s(1);
                            end if;
                        end if;
                        if s_state = S_HIGH and bitn = 0 and
                           byten = nbytes - 1 then
                            s_state <= S_TAIL;
                        else
                            if s_state = S_HIGH then
                                if bitn = 0 then
                                    bitn  <= 7;
                                    byten <= byten + 1;
                                else
                                    bitn <= bitn - 1;
                                end if;
                            end if;
                            sclk_r  <= '0';
                            s_state <= S_LOW;
                        end if;
                    when S_LOW =>
                        sclk_r  <= '1';
                        s_state <= S_HIGH;
                    -- son bit: CS'yi birak, bir yarim periyot bosluk
                    when others =>
                        if cs_r = '0' then
                            cs_r <= '1';
                        else
                            s_state <= S_IDLE;
                            s_busy  <= '0';
                        end if;
                end case;
            end if;
            -- MOSI: SCLK duserken bu bitin degeri
            if s_state /= S_IDLE then
                mosi_r <= tx(byten)(bitn);
            end if;
        end if;
    end process;

    ----------------------------------------------------------------
    -- sira yurutucu + paketleyici
    ----------------------------------------------------------------
    seq : process(clk)
        variable w   : integer range 0 to 15;
    begin
        if rising_edge(clk) then
            s_go  <= '0';

            if pkt_done = '1' then
                ready <= '0';
            end if;

            if reset_n = '0' then
                m_state <= M_BOOT;
                tmr     <= 0;
                issued  <= '0';
                nfill   <= 0;
                ready   <= '0';
                dropped <= '0';
            else
                if since < T_POLL then
                    since <= since + 1;
                end if;
                if scnt < T_STAT then
                    scnt <= scnt + 1;
                end if;

                -- islem verildiyse SPI motorunun bitmesini bekle
                if issued = '1' then
                    if s_go = '0' and s_busy = '0' then
                        issued <= '0';
                        case m_state is
                            when M_RESET =>
                                tmr     <= 0;
                                m_state <= M_RWAIT;
                            when M_WHO =>
                                if rx(1) /= x"12" then
                                    who_bad <= '1';
                                end if;
                                ci      <= 0;
                                m_state <= M_CFG;
                            when M_CFG =>
                                ci <= ci + 1;
                            -- INT_STATUS bit0 = DATA_RDY: veriyi oku
                            when M_STAT =>
                                if rx(1)(0) = '1' then
                                    t_samp  <= t_ask;
                                    since   <= 0;
                                    polled  <= '0';
                                    tx      <= (0 => x"BB",
                                                others => x"00");
                                    nbytes  <= 15;
                                    s_go    <= '1';
                                    issued  <= '1';
                                    m_state <= M_READ;
                                else
                                    m_state <= M_WAIT;
                                end if;
                            when M_READ =>
                                m_state <= M_STORE;
                            when others => null;
                        end case;
                    end if;
                else
                    case m_state is

                        when M_BOOT =>
                            if tmr = BOOT_CLK - 1 then
                                m_state <= M_RESET;
                            else
                                tmr <= tmr + 1;
                            end if;

                        -- PWR_MGMT_1 = 0x80: cihaz reset
                        when M_RESET =>
                            tx(0)  <= x"6B";
                            tx(1)  <= x"80";
                            nbytes <= 2;
                            s_go   <= '1';
                            issued <= '1';

                        -- reset sonrasi bekle
                        when M_RWAIT =>
                            if tmr = BOOT_CLK - 1 then
                                m_state <= M_WHO;
                            else
                                tmr <= tmr + 1;
                            end if;

                        -- WHO_AM_I oku (0x75 -> 0x12)
                        when M_WHO =>
                            tx(0)  <= x"F5";
                            tx(1)  <= x"00";
                            nbytes <= 2;
                            s_go   <= '1';
                            issued <= '1';

                        when M_CFG =>
                            if ci = CFG'length then
                                m_state <= M_WAIT;
                            else
                                tx(0)  <= CFG(ci)(15 downto 8);
                                tx(1)  <= CFG(ci)(7 downto 0);
                                nbytes <= 2;
                                s_go   <= '1';
                                issued <= '1';
                            end if;

                        -- 50 us'de bir INT_STATUS sor; DATA_RDY hic
                        -- gelmezse (ya da sensor yoksa) zamanlayici
                        when M_WAIT =>
                            if since = T_POLL then
                                t_samp  <= timebase;
                                since   <= 0;
                                polled  <= '1';
                                tx      <= (0 => x"BB", others => x"00");
                                nbytes  <= 15;
                                s_go    <= '1';
                                issued  <= '1';
                                m_state <= M_READ;
                            elsif who_bad = '0' and since >= T_MIN
                                  and scnt = T_STAT then
                                t_ask   <= timebase;
                                scnt    <= 0;
                                tx(0)   <= x"BA";
                                tx(1)   <= x"00";
                                nbytes  <= 2;
                                s_go    <= '1';
                                issued  <= '1';
                                m_state <= M_STAT;
                            end if;

                        -- rx: 1..14 = ax ay az temp gx gy gz
                        when M_STORE =>
                            if nfill = 0 then
                                fill(0) <= MARK;
                                fill(2) <= t_samp(63 downto 32);
                                fill(3) <= t_samp(31 downto 0);
                                f_flags <= '1' & ACC_FS & GYRO_FS
                                           & polled & dropped & who_bad;
                            end if;
                            w := 4 + nfill * 3;
                            fill(w)     <= rx(9) & rx(10) & rx(11)
                                           & rx(12);
                            fill(w + 1) <= rx(13) & rx(14) & rx(1)
                                           & rx(2);
                            fill(w + 2) <= rx(3) & rx(4) & rx(5)
                                           & rx(6);
                            nfill   <= nfill + 1;
                            m_state <= M_WAIT;

                        when others => null;
                    end case;
                end if;

                -- dolan paketi gonderime ver (onceki gitmediyse dusur)
                if nfill = 4 and m_state = M_WAIT then
                    if ready = '0' or pkt_done = '1' then
                        outp    <= fill;
                        outp(1) <= x"03" & f_flags & x"0130";
                        ready   <= '1';
                        dropped <= '0';
                    else
                        dropped <= '1';
                    end if;
                    nfill <= 0;
                end if;
            end if;
        end if;
    end process;

end rtl;
