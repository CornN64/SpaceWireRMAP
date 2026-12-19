-------------------------------------------------------------------------------
-- Behavioural stand-in for the external SpaceWireCODECIP, for simulation only.
--
-- It has the same entity name, generic and ports as the real CODEC
-- (SpaceWireCODECIP_100MHz), so RMAPTargetIP can be simulated without the CODEC
-- sources. Compile either this model or the real CODEC, never both. Instead of serialising SpaceWire it
-- exposes the CODEC's FIFO interface to the testbench through the global
-- signals in tb_RMAPCodecModelPackage:
--   * receive side : the testbench pushes 9-bit N-Chars (bit 8 = control flag,
--                    EOP = '1'&x"00", EEP = '1'&x"01") into a receive FIFO that
--                    RMAPTargetIP reads exactly like the real receive FIFO
--                    (standard FIFO, data valid one clock after readEnable).
--   * transmit side: every character written by RMAPTargetIP to the transmit
--                    FIFO is presented to the testbench on modelTxData /
--                    modelTxWrite; modelTxFull lets the testbench apply
--                    back-pressure.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;

package tb_RMAPCodecModelPackage is
    -- driven by the testbench
    signal modelRxData  : std_logic_vector (8 downto 0) := (others => '0');
    signal modelRxWrite : std_logic                     := '0';
    signal modelTxFull  : std_logic                     := '0';
    -- driven by the CODEC model
    signal modelTxData  : std_logic_vector (8 downto 0) := (others => '0');
    signal modelTxWrite : std_logic                     := '0';
    signal modelRxLevel : natural                       := 0;
end package;

library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;
use work.tb_RMAPCodecModelPackage.all;

entity SpaceWireCODECIP is
    generic (LoopBack : integer := 0);
    port (
        clock                       : in  std_logic;
        transmitClock               : in  std_logic;
        receiveClock                : in  std_logic;
        reset                       : in  std_logic;
        transmitFIFOWriteEnable     : in  std_logic;
        transmitFIFODataIn          : in  std_logic_vector (8 downto 0);
        transmitFIFOFull            : out std_logic;
        transmitFIFODataCount       : out std_logic_vector (5 downto 0);
        receiveFIFOReadEnable       : in  std_logic;
        receiveFIFODataOut          : out std_logic_vector (8 downto 0);
        receiveFIFOFull             : out std_logic;
        receiveFIFOEmpty            : out std_logic;
        receiveFIFODataCount        : out std_logic_vector (5 downto 0);
        tickIn                      : in  std_logic;
        timeIn                      : in  std_logic_vector (5 downto 0);
        controlFlagsIn              : in  std_logic_vector (1 downto 0);
        tickOut                     : out std_logic;
        timeOut                     : out std_logic_vector (5 downto 0);
        controlFlagsOut             : out std_logic_vector (1 downto 0);
        linkStart                   : in  std_logic;
        linkDisable                 : in  std_logic;
        autoStart                   : in  std_logic;
        linkStatus                  : out std_logic_vector (15 downto 0);
        errorStatus                 : out std_logic_vector (7 downto 0);
        transmitClockDivideValue    : in  std_logic_vector (5 downto 0);
        creditCount                 : out std_logic_vector (5 downto 0);
        outstandingCount            : out std_logic_vector (5 downto 0);
        transmitActivity            : out std_logic;
        receiveActivity             : out std_logic;
        dout                        : out std_logic;
        sout                        : out std_logic;
        din                         : in  std_logic;
        sin                         : in  std_logic;
        statisticalInformation      : out std_logic_vector (8*32-1 downto 0);
        statisticalInformationClear : in  std_logic
        );
end SpaceWireCODECIP;

architecture model of SpaceWireCODECIP is
    constant cDepth : natural := 16384;
    type fifoArray is array (0 to cDepth - 1) of std_logic_vector (8 downto 0);
    signal count : natural range 0 to cDepth := 0;
begin

    receiveFIFO : process (clock, reset)
        variable memory : fifoArray;
        variable wp, rp : natural range 0 to cDepth - 1 := 0;
        variable n      : natural range 0 to cDepth     := 0;
    begin
        if (reset = '1') then
            wp := 0; rp := 0; n := 0;
            count              <= 0;
            receiveFIFODataOut <= (others => '0');
        elsif rising_edge (clock) then
            if (receiveFIFOReadEnable = '1' and n > 0) then
                receiveFIFODataOut <= memory (rp);
                rp := (rp + 1) mod cDepth;
                n  := n - 1;
            end if;
            if (modelRxWrite = '1') then
                assert n < cDepth report "CODEC model receive FIFO overflow" severity failure;
                memory (wp) := modelRxData;
                wp := (wp + 1) mod cDepth;
                n  := n + 1;
            end if;
            count <= n;
        end if;
    end process;

    receiveFIFODataCount <= std_logic_vector (to_unsigned (count, 6)) when count < 63 else "111111";
    modelRxLevel         <= count;

    transmitFIFO : process (clock)
    begin
        if rising_edge (clock) then
            modelTxWrite <= transmitFIFOWriteEnable;
            modelTxData  <= transmitFIFODataIn;
        end if;
    end process;
    transmitFIFOFull <= modelTxFull;

    tickOut                <= '0';
    timeOut                <= (others => '0');
    controlFlagsOut        <= (others => '0');
    linkStatus             <= x"0100";      -- link established
    errorStatus            <= (others => '0');
    creditCount            <= (others => '0');
    outstandingCount       <= (others => '0');
    transmitActivity       <= '0';
    receiveActivity        <= '0';
    dout                   <= '0';
    sout                   <= '0';
    statisticalInformation <= (others => '0');
    transmitFIFODataCount  <= (others => '0');
    receiveFIFOFull        <= '1' when count >= cDepth else '0';
    receiveFIFOEmpty       <= '1' when count = 0 else '0';

end model;
