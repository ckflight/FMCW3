----------------------------------------------------------------------------------
-- sd_boot.vhd : acilista USB / SD modu secimi (40 MHz)
--
-- Acilistan sonra BOOT_WAIT (5 s) boyunca USB'den bayt gelirse USB modu.
-- Gelmezse ve kartta gecerli ayar varsa SD modu:
--   (ayarda "PPS bekle" varsa ilk PPS'i bekler, en fazla PPS_MAX saniye)
--   karttaki 24 baytlik paketi config modulune USB FIFO'su gibi verir.
--   Paket oradan MicroBlaze'e gider; MicroBlaze bunu PC'den gelmis gibi
--   isler (ADF4158'i kurar, ramp'i baslatir). MicroBlaze kodu degismez.
-- SD modundayken USB'den bayt gelirse (PC baglandi) SD modu biter:
--   PC'nin 'S' + paketi her zamanki gibi isler, karttaki kayit kapanir.
--
-- Arayuz config modulunun USB okuma arayuzu ile ayni (standart FIFO:
-- rd_en'den bir saat sonra veri hazir).
----------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sd_boot is
    generic (
        BOOT_WAIT : integer := 200_000_000;   -- 5 s @ 40 MHz
        SEC_TICKS : integer := 40_000_000;    -- 1 s
        PPS_MAX   : integer := 600            -- en fazla 10 dk PPS bekle
    );
    port (
        clk        : in  std_logic;           -- 40 MHz
        reset_n    : in  std_logic;
        usb_empty  : in  std_logic;           -- USB alici FIFO'su bos mu
        cfg_valid  : in  std_logic;           -- sd_card (100 MHz alani)
        cfg_pkt    : in  std_logic_vector(191 downto 0);
        cfg_flags  : in  std_logic_vector(7 downto 0);
        pps        : in  std_logic;           -- GPS PPS (asenkron)
        sd_mode    : out std_logic;           -- 1: SD modu
        src_active : out std_logic;           -- 1: paket veriliyor
        src_empty  : out std_logic;
        src_data   : out std_logic_vector(7 downto 0);
        src_rd_en  : in  std_logic;
        dbg        : out std_logic_vector(2 downto 0)
    );
end sd_boot;

architecture rtl of sd_boot is

    type b_state_t is (B_WAIT, B_PPS, B_FEED, B_RUN, B_USB);
    signal st      : b_state_t := B_WAIT;
    signal cnt     : integer range 0 to BOOT_WAIT := 0;
    signal secs    : integer range 0 to PPS_MAX := 0;
    signal idx     : integer range 0 to 24 := 0;
    signal dout    : std_logic_vector(7 downto 0) := (others => '0');
    signal ok_s    : std_logic_vector(1 downto 0) := "00";
    signal pps_s   : std_logic_vector(2 downto 0) := "000";

begin

    sd_mode    <= '1' when st = B_FEED or st = B_RUN else '0';
    src_active <= '1' when st = B_FEED else '0';
    src_empty  <= '0' when st = B_FEED and idx < 24 else '1';
    src_data   <= dout;
    dbg        <= std_logic_vector(to_unsigned(b_state_t'pos(st), 3));

    process(clk)
    begin
        if rising_edge(clk) then
            ok_s  <= ok_s(0) & cfg_valid;
            pps_s <= pps_s(1 downto 0) & pps;

            if reset_n = '0' then
                st   <= B_WAIT;
                cnt  <= 0;
                secs <= 0;
                idx  <= 0;
            else
                case st is

                    -- PC baglanirsa USB modu; 5 s sonra kart ayari varsa SD
                    when B_WAIT =>
                        if usb_empty = '0' then
                            st <= B_USB;
                        elsif cnt = BOOT_WAIT then
                            cnt <= 0;
                            if ok_s(1) = '0' then
                                st <= B_USB;
                            elsif cfg_flags(0) = '1' then
                                st <= B_PPS;
                            else
                                st <= B_FEED;
                            end if;
                        else
                            cnt <= cnt + 1;
                        end if;

                    -- ilk PPS yukselen kenari (ya da zaman asimi)
                    when B_PPS =>
                        if usb_empty = '0' then
                            st <= B_USB;
                        elsif pps_s(2) = '0' and pps_s(1) = '1' then
                            st <= B_FEED;
                        elsif cnt = SEC_TICKS then
                            cnt <= 0;
                            if secs = PPS_MAX then
                                st <= B_FEED;
                            else
                                secs <= secs + 1;
                            end if;
                        else
                            cnt <= cnt + 1;
                        end if;

                    -- 24 bayti FIFO gibi ver: rd_en gelince bayt ciksin
                    when B_FEED =>
                        if src_rd_en = '1' and idx < 24 then
                            dout <= cfg_pkt(191 - 8 * idx downto 184 - 8 * idx);
                            idx  <= idx + 1;
                        elsif idx = 24 and src_rd_en = '0' then
                            st <= B_RUN;
                        end if;

                    -- SD modunda kayit; PC baglanirsa USB devralir
                    when B_RUN =>
                        if usb_empty = '0' then
                            st <= B_USB;
                        end if;

                    when B_USB =>
                        null;

                end case;
            end if;
        end if;
    end process;

end rtl;
