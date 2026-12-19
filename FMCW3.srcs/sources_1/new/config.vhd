library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

entity config is
    generic (
        PACKET_SIZE : integer := 24 -- python script sends 24 byte
    );
    port (
        clk_40mhz        : in  std_logic;
        clk_100mhz       : in  std_logic;
        
        reset_n          : in  std_logic; -- active low
        soft_reset_n     : in  std_logic;     
        
        usb_rx_empty     : in  std_logic;
        usb_rx_readdata  : in  std_logic_vector(7 downto 0); 
        usb_rx_read_en   : out std_logic;
        
        config_done      : out std_logic;
        
        -- AXI-Stream TX (MicroBlaze → VHDL)
        fifotx_tdata     : in std_logic_vector(31 downto 0);
        fifotx_tlast     : in std_logic;
        fifotx_tready    : out std_logic;
        fifotx_tvalid    : in std_logic;
        
        -- AXI-Stream RX (VHDL → MicroBlaze)
        fiforx_tdata     : out std_logic_vector(31 downto 0);
        fiforx_tlast     : out std_logic;
        fiforx_tready    : in std_logic;
        fiforx_tvalid    : out std_logic
    );
end config;

architecture Behavioral of config is

    -- State machine
    type config_state_type is (st_idle, st_read, st_wait, st_trig_write, st_store, st_done);
    signal config_st : config_state_type := st_idle;
    
    type fifo_state_type is (st_idle, st_trig_read, st_wait_data, st_send, st_done);
    signal fifo_st : fifo_state_type := st_idle;

    -- Counter and storage
    signal byte_counter                         : integer range 0 to PACKET_SIZE-1 := 0;    
    signal config_bytes_ready                   : std_logic := '0';    
    signal config_ready_sync, config_ready_d    : std_logic := '0';
    
    signal fifo_byte_index                      : integer range 0 to PACKET_SIZE-1 := 0;
    
    signal s_config_done                        : std_logic := '0';
    
    component fifo_generator_1
    PORT (
        rst         : IN STD_LOGIC;
        wr_clk      : IN STD_LOGIC;
        rd_clk      : IN STD_LOGIC;
        din         : IN STD_LOGIC_VECTOR(7 DOWNTO 0);
        wr_en       : IN STD_LOGIC;
        rd_en       : IN STD_LOGIC;
        dout        : OUT STD_LOGIC_VECTOR(7 DOWNTO 0);
        full        : OUT STD_LOGIC;
        empty       : OUT STD_LOGIC
    );
    end component;
    
    signal s_din        : std_logic_vector(7 downto 0) := (others => '0');
    signal s_dout       : std_logic_vector(7 downto 0) := (others => '0');
    signal s_wr_en      : std_logic := '0';
    signal s_rd_en      : std_logic := '0';
    signal s_fifo_full  : std_logic := '0';
    signal s_fifo_empty : std_logic := '0';
    
    signal reset        : std_logic;
    
begin

    config_fifo : fifo_generator_1
    PORT MAP(        
        rst         => reset,         
        wr_clk      => clk_40mhz,
        rd_clk      => clk_100mhz,
        din         => s_din,
        wr_en       => s_wr_en,
        rd_en       => s_rd_en,
        dout        => s_dout,
        full        => s_fifo_full,
        empty       => s_fifo_empty
    );
    
    reset <= (not reset_n) or (not soft_reset_n);

    -- mb to vhdl part not used for now. vhdl will be seen ready but logic to read data is not implemented yet. 
    fifotx_tready <= '1';
    
    config_done <= s_config_done;
    
    process(clk_40mhz, reset_n, soft_reset_n)
    begin
        
        -- Instead of handshaking microlbaze issues a soft reset to reset config and control so it starts again for new radar op
        if reset_n = '0' or soft_reset_n = '0' then
            config_st                   <= st_idle;
            byte_counter                <=  0;
            usb_rx_read_en              <= '0'; -- 1 is active 0 is not
            s_config_done               <= '0'; -- not done
            config_bytes_ready          <= '0'; 
            
            s_wr_en                     <= '0';
            s_din                       <= (others => '0');
            
        elsif rising_edge(clk_40mhz) then
            
            case config_st is

                when st_idle =>
                    
                    s_config_done    <= '0';
                    usb_rx_read_en <= '0'; 
                    
                    s_wr_en      <= '0';
                    s_din        <= (others => '0');
                    
                    if usb_rx_empty = '0' then -- not empty so read
                        config_st <= st_read;
                    end if;

                when st_read =>
                    usb_rx_read_en <= '1';   -- assert read for one clock
                    config_st <= st_wait;

                when st_wait =>
                    usb_rx_read_en <= '0';   -- deassert read
                    config_st <= st_trig_write;                 

                when st_trig_write =>
                    
                    -- paketin ilk byte'i '=' degilse at (araya kacan
                    -- 'S' gibi byte'lar MicroBlaze'i kaydirmasin)
                    if byte_counter = 0 and usb_rx_readdata /= x"3D" then
                        s_wr_en   <= '0';
                        config_st <= st_idle;

                    -- prepare data and trigger fifo write
                    elsif s_fifo_full = '0' then
                        s_wr_en <= '1';
                        s_din <= usb_rx_readdata; 
                        config_st <= st_store;
                    else
                        s_wr_en <= '0';
                        config_st <= st_trig_write;                                   
                    end if;
                    
                when st_store =>
                    
                    s_wr_en <= '0';
                    
                    if byte_counter = PACKET_SIZE-1 then                        
                        config_st <= st_done;
                    else
                        byte_counter <= byte_counter + 1;
                                                
                        if usb_rx_empty = '0' then
                            config_st <= st_read;
                        else
                            config_st <= st_idle;  -- wait until data available again
                        end if;
                    end if;
                
                when st_done =>                                        
                    byte_counter <= 0;
                    usb_rx_read_en <= '0';
                    s_config_done <= '1';
                    config_bytes_ready <= '1';
                    
                    s_wr_en      <= '0';
                    s_din        <= (others => '0');
                    
                    config_st <= st_done; -- from here the received packet will be sent
                    
                when others =>
                    config_st <= st_idle;

            end case;
        end if;
    end process;

    process(clk_100mhz)
    begin
        if rising_edge(clk_100mhz) then
            config_ready_d    <= config_bytes_ready;
            config_ready_sync <= config_ready_d;
        end if;
    end process;
    
    process(clk_100mhz, reset_n, soft_reset_n)
    begin
        if reset_n = '0' or soft_reset_n = '0' then
            fifo_st <= st_idle;
            fifo_byte_index <= 0;
            fiforx_tlast <= '0';
            fiforx_tvalid <= '0';
            fiforx_tdata <= (31 downto 0 => '0');
            
            s_rd_en <= '0';
            
        elsif rising_edge(clk_100mhz) then
            
            case fifo_st is
                
                when st_idle =>
                    s_rd_en         <= '0';
                    fiforx_tlast    <= '0';
                    fiforx_tvalid   <= '0';
                    
                    if config_ready_sync = '1' then
                        fifo_byte_index <= 0;
                        fifo_st         <= st_trig_read;                                                
                    end if;
                
                when st_trig_read =>
                    s_rd_en       <= '0';
                    fiforx_tvalid <= '0';
                    fiforx_tlast  <= '0';
                
                    if s_fifo_empty = '0' then
                        s_rd_en <= '1';
                        fifo_st <= st_wait_data;
                    end if;
                
                -- one more cycle to be sure
                when st_wait_data =>
                    s_rd_en       <= '0';
                    fiforx_tvalid <= '0';
                    fifo_st       <= st_send;
                
                when st_send =>
                    fiforx_tvalid <= '1';  -- keep asserted
                    
                    fiforx_tdata  <= (31 downto 8 => '0') & s_dout;
                    
                    -- Tlast check
                    if fifo_byte_index = PACKET_SIZE - 1 then
                        fiforx_tlast <= '1';
                    else
                        fiforx_tlast <= '0';
                    end if;
                    
                    -- check if microblaze fifo ready
                    if fiforx_tready = '1' then
                        if fifo_byte_index = PACKET_SIZE - 1 then
                            fifo_st <= st_done;
                        else
                            fifo_byte_index <= fifo_byte_index + 1;
                            fifo_st <= st_trig_read;
                        end if;
                    end if;
                                
                when st_done =>
                    fiforx_tvalid <= '0';
                    fiforx_tlast <= '0';
                    fiforx_tdata <= (31 downto 0 => '0');
                    --fifo_st <= st_idle; -- reset or soft_reset will make it start again               
                
                when others =>
                    fifo_st <= st_idle;
            
            end case;
        
        end if;
    
    
    end process;
    
end Behavioral;
