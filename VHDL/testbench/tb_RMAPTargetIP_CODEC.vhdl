-------------------------------------------------------------------------------
-- Integration testbench: RMAPTargetIP with the real SpaceWire CODEC.
--
-- Two unmodified SpaceWireCODECIP instances (repository SpaceWireCODECIP_100MHz)
-- are connected through their Data/Strobe lines:
--
--   initiator CODEC  <== D/S ==>  RMAPTargetIP (CODEC + decoder + DMA) -- memory
--
-- The testbench plays the RMAP initiator through the FIFO interface of the
-- initiator CODEC. The clocks of the two nodes are unrelated (target 50/100/166
-- MHz, initiator 50/80/150 MHz with a phase offset), so the link runs at 100
-- Mb/s in one direction and 80 Mb/s in the other.
--
-- Checks: link start, write/read/RMW over the link, verified write with a data
-- CRC error, reply address handling, a 1 KiB write and read (flow control over
-- the link), time-code pass-through and the statistics counters on the
-- RMAPTargetIP statisticalInformation port.
--
-- Compile the CODEC sources, then RMAPTargetIPPackage, BufferFIFO8x2k, CRCRom,
-- Decoder, DMAController, RMAPTargetIP and this file (VHDL-2008). Do not
-- compile tb_SpaceWireCODECIP_model.vhdl into the same library.
-- Run for gBusWidth = 8, 16 and 32.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;
use std.textio.all;
use work.RMAPTargetIPPackage.all;

entity tb_RMAPTargetIP_CODEC is
    generic (gBusWidth : integer := 32);
end tb_RMAPTargetIP_CODEC;

architecture sim of tb_RMAPTargetIP_CODEC is

    constant cNB  : integer := gBusWidth / 8;
    constant cTLA : integer := 16#FE#;
    constant cILA : integer := 16#67#;
    constant cKey : integer := 16#5A#;

    type memArray is array (0 to 65535) of std_logic_vector (7 downto 0);
    function initMemory return memArray is
        variable m : memArray;
    begin
        for i in m'range loop
            m (i) := std_logic_vector (to_unsigned ((i * 7 + 3 + i / 256) mod 256, 8));
        end loop;
        return m;
    end function;

    -- target node clocks
    signal clock, txClock, rxClock    : std_logic := '0';
    -- initiator node clocks
    signal iClock, iTxClock, iRxClock : std_logic := '0';
    signal reset                      : std_logic := '1';
    signal done                       : boolean   := false;

    -- SpaceWire link
    signal dTI, sTI, dIT, sIT : std_logic;  -- TI: target -> initiator, IT: initiator -> target

    -- target side
    signal memory                  : memArray := initMemory;
    signal busMasterCycleOut       : std_logic;
    signal busMasterStrobeOut      : std_logic;
    signal busMasterAddressOut     : std_logic_vector (31 downto 0);
    signal busMasterByteEnableOut  : std_logic_vector (cNB - 1 downto 0);
    signal busMasterDataIn         : std_logic_vector (gBusWidth - 1 downto 0) := (others => '0');
    signal busMasterDataOut        : std_logic_vector (gBusWidth - 1 downto 0);
    signal busMasterWriteEnableOut : std_logic;
    signal busMasterReadEnableOut  : std_logic;
    signal busMasterAcknowledgeIn  : std_logic := '0';
    signal busMasterTimeOutErrorIn : std_logic := '0';
    signal tLinkStatus             : std_logic_vector (15 downto 0);
    signal tTickOut                : std_logic;
    signal tTimeOut                : std_logic_vector (5 downto 0);
    signal tControlFlagsOut        : std_logic_vector (1 downto 0);
    signal rmapErrorCode           : std_logic_vector (7 downto 0);
    signal statisticalInformation  : std_logic_vector (8*32-1 downto 0);

    -- initiator side (CODEC FIFO interface)
    signal iTxWrite    : std_logic := '0';
    signal iTxData     : std_logic_vector (8 downto 0) := (others => '0');
    signal iTxFull     : std_logic;
    signal iRxRead     : std_logic := '0';
    signal iRxData     : std_logic_vector (8 downto 0);
    signal iRxEmpty    : std_logic;
    signal iLinkStatus : std_logic_vector (15 downto 0);
    signal iTickIn     : std_logic := '0';
    signal iTimeIn     : std_logic_vector (5 downto 0) := (others => '0');
    signal iFlagsIn    : std_logic_vector (1 downto 0) := (others => '0');

    -- received time-code log (target side)
    signal tickCount : natural := 0;
    signal lastTime  : std_logic_vector (5 downto 0) := (others => '0');
    signal lastFlags : std_logic_vector (1 downto 0) := (others => '0');

    component SpaceWireCODECIP is
        generic (LoopBack : integer := 0);
        port (
            clock                       : in  std_logic;
            transmitClock               : in  std_logic;
            receiveClock                : in  std_logic;
            reset                       : in  std_logic;
            transmitFIFOWriteEnable     : in  std_logic;
            transmitFIFODataIn          : in  std_logic_vector(8 downto 0);
            transmitFIFOFull            : out std_logic;
            transmitFIFODataCount       : out std_logic_vector(5 downto 0);
            receiveFIFOReadEnable       : in  std_logic;
            receiveFIFODataOut          : out std_logic_vector(8 downto 0);
            receiveFIFOFull             : out std_logic;
            receiveFIFOEmpty            : out std_logic;
            receiveFIFODataCount        : out std_logic_vector(5 downto 0);
            tickIn                      : in  std_logic;
            timeIn                      : in  std_logic_vector(5 downto 0);
            controlFlagsIn              : in  std_logic_vector(1 downto 0);
            tickOut                     : out std_logic;
            timeOut                     : out std_logic_vector(5 downto 0);
            controlFlagsOut             : out std_logic_vector(1 downto 0);
            linkStart                   : in  std_logic;
            linkDisable                 : in  std_logic;
            autoStart                   : in  std_logic;
            linkStatus                  : out std_logic_vector(15 downto 0);
            errorStatus                 : out std_logic_vector(7 downto 0);
            transmitClockDivideValue    : in  std_logic_vector(5 downto 0);
            creditCount                 : out std_logic_vector(5 downto 0);
            outstandingCount            : out std_logic_vector(5 downto 0);
            transmitActivity            : out std_logic;
            receiveActivity             : out std_logic;
            dout                        : out std_logic;
            sout                        : out std_logic;
            din                         : in  std_logic;
            sin                         : in  std_logic;
            statisticalInformation      : out std_logic_vector(8*32-1 downto 0);
            statisticalInformationClear : in  std_logic
            );
    end component;

begin

    clock    <= not clock    after 10 ns  when not done;   -- 50 MHz
    txClock  <= not txClock  after 5 ns   when not done;   -- 100 MHz
    rxClock  <= not rxClock  after 3 ns   when not done;   -- 166.7 MHz
    iClock   <= not iClock   after 10 ns  when not done;   -- 50 MHz (phase offset below)
    iTxClock <= not iTxClock after 6.25 ns when not done;  -- 80 MHz
    iRxClock <= not iRxClock after 3.33 ns when not done;  -- 150 MHz

    reset <= '0' after 1 us;

    ----------------------------------------------------------------------
    -- Device under test: RMAP target with the real CODEC inside.
    ----------------------------------------------------------------------
    dut : entity work.RMAPTargetIP
        generic map (gBusWidth => gBusWidth)
        port map (
            clock => clock, reset => reset,
            transmitClock => txClock, receiveClock => rxClock,
            spaceWireDataIn => dIT, spaceWireStrobeIn => sIT,
            spaceWireDataOut => dTI, spaceWireStrobeOut => sTI,
            busMasterCycleOut => busMasterCycleOut,
            busMasterStrobeOut => busMasterStrobeOut,
            busMasterAddressOut => busMasterAddressOut,
            busMasterByteEnableOut => busMasterByteEnableOut,
            busMasterDataIn => busMasterDataIn,
            busMasterDataOut => busMasterDataOut,
            busMasterWriteEnableOut => busMasterWriteEnableOut,
            busMasterReadEnableOut => busMasterReadEnableOut,
            busMasterAcknowledgeIn => busMasterAcknowledgeIn,
            busMasterTimeOutErrorIn => busMasterTimeOutErrorIn,
            tickIn => '0', timeIn => (others => '0'), controlFlagsIn => (others => '0'),
            tickOut => tTickOut, timeOut => tTimeOut, controlFlagsOut => tControlFlagsOut,
            linkStart => '0', linkDisable => '0', autoStart => '1',
            linkStatus => tLinkStatus, errorStatus => open,
            transmitClockDivideValue => "000000",
            commandStateOut => open, replyStateOut => open,
            rmapLogicalAddressOut => open, rmapCommandOut => open, rmapKeyOut => open,
            rmapInstructionOut => open, rmapInitiatorLogicalAddressOut => open,
            rmapTransactionIDOut => open, rmapExtendedAddressOut => open,
            rmapAddressOut => open, rmapDataLengthOut => open,
            requestAuthorization => open,
            authorizeIn => '1', rejectIn => '0', replyStatusIn => x"00",
            rmapErrorCode => rmapErrorCode, errorIndication => open,
            writeDataIndication => open, readDataIndication => open,
            rmwDataIndication => open,
            statisticalInformationClear => '0', statisticalInformation => statisticalInformation);

    ----------------------------------------------------------------------
    -- Initiator node: a second, unmodified CODEC.
    ----------------------------------------------------------------------
    initiator : SpaceWireCODECIP
        port map (
            clock => iClock, transmitClock => iTxClock, receiveClock => iRxClock, reset => reset,
            transmitFIFOWriteEnable => iTxWrite, transmitFIFODataIn => iTxData,
            transmitFIFOFull => iTxFull, transmitFIFODataCount => open,
            receiveFIFOReadEnable => iRxRead, receiveFIFODataOut => iRxData,
            receiveFIFOFull => open, receiveFIFOEmpty => iRxEmpty, receiveFIFODataCount => open,
            tickIn => iTickIn, timeIn => iTimeIn, controlFlagsIn => iFlagsIn,
            tickOut => open, timeOut => open, controlFlagsOut => open,
            linkStart => '1', linkDisable => '0', autoStart => '0',
            linkStatus => iLinkStatus, errorStatus => open,
            transmitClockDivideValue => "000000",
            creditCount => open, outstandingCount => open,
            transmitActivity => open, receiveActivity => open,
            dout => dIT, sout => sIT, din => dTI, sin => sTI,
            statisticalInformation => open, statisticalInformationClear => '0');

    ----------------------------------------------------------------------
    -- Bus slave: memory with 0..3 wait states.
    ----------------------------------------------------------------------
    busSlave : process (clock)
        type slaveState is (idle, busy, waitLow);
        variable st   : slaveState := idle;
        variable cnt  : integer    := 0;
        variable seed : natural    := 12345;
        variable base, lane : integer;
    begin
        if rising_edge (clock) then
            busMasterAcknowledgeIn <= '0';
            case st is
                when idle =>
                    if (busMasterStrobeOut = '1') then
                        seed := (seed * 1103 + 12345) mod 1000003;
                        cnt  := (seed / 7) mod 4;
                        st   := busy;
                    end if;
                when busy =>
                    if (cnt > 0) then
                        cnt := cnt - 1;
                    else
                        base := to_integer (unsigned (busMasterAddressOut (15 downto 0)));
                        for k in 0 to cNB - 1 loop
                            lane := cNB - 1 - k;    -- big-endian
                            if (busMasterWriteEnableOut = '1') then
                                if (busMasterByteEnableOut (lane) = '1') then
                                    memory ((base + k) mod 65536) <= busMasterDataOut (lane * 8 + 7 downto lane * 8);
                                end if;
                            else
                                busMasterDataIn (lane * 8 + 7 downto lane * 8) <= memory ((base + k) mod 65536);
                            end if;
                        end loop;
                        busMasterAcknowledgeIn <= '1';
                        st := waitLow;
                    end if;
                when waitLow =>
                    if (busMasterStrobeOut = '0') then
                        st := idle;
                    end if;
            end case;
        end if;
    end process;

    timeCodeLog : process (clock)
    begin
        if rising_edge (clock) then
            if (tTickOut = '1') then
                tickCount <= tickCount + 1;
                lastTime  <= tTimeOut;
                lastFlags <= tControlFlagsOut;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------------
    -- Test sequencer (initiator).
    ----------------------------------------------------------------------
    sequencer : process
        type byteBuf is array (0 to 4095) of integer;
        variable pkt, exp, rx : byteBuf;
        variable plen, elen, rlen : integer;
        variable shadow   : memArray := initMemory;
        variable nPass, nFail : natural := 0;
        variable tid      : integer := 16#2000#;
        variable nCmd, nRep : natural := 0;
        variable L        : line;
        variable ok       : boolean;
        variable term     : integer;
        variable v        : integer;

        function crc (b : byteBuf; first, last : integer) return integer is
            variable c : unsigned (7 downto 0) := x"00";
        begin
            for i in first to last loop
                c := c xor to_unsigned (b (i), 8);
                for k in 0 to 7 loop
                    if c (0) = '1' then c := ('0' & c (7 downto 1)) xor x"E0";
                    else c := '0' & c (7 downto 1); end if;
                end loop;
            end loop;
            return to_integer (c);
        end function;

        function hex2 (x : integer) return string is
            constant h : string (1 to 16) := "0123456789ABCDEF";
        begin
            return h (x / 16 + 1) & h (x mod 16 + 1);
        end function;

        procedure result (name : string; pass : boolean; detail : string := "") is
        begin
            if pass then
                nPass := nPass + 1;
                report "PASS  " & name;
            else
                nFail := nFail + 1;
                report "FAIL  " & name & "  " & detail severity error;
            end if;
        end procedure;

        -- command header; ra holds the reply address bytes (count = 4 * ral)
        procedure header (cmd, ral : integer; ra : byteBuf; addr, dl : integer) is
            variable h0 : integer;
        begin
            tid  := tid + 1;
            pkt (0) := cTLA; pkt (1) := 1;
            pkt (2) := 16#40# + cmd * 4 + ral;
            pkt (3) := cKey;
            plen := 4;
            for i in 0 to 4 * ral - 1 loop
                pkt (plen) := ra (i); plen := plen + 1;
            end loop;
            pkt (plen) := cILA; pkt (plen + 1) := tid / 256; pkt (plen + 2) := tid mod 256;
            pkt (plen + 3) := 0;
            pkt (plen + 4) := (addr / 16777216) mod 256; pkt (plen + 5) := (addr / 65536) mod 256;
            pkt (plen + 6) := (addr / 256) mod 256;      pkt (plen + 7) := addr mod 256;
            pkt (plen + 8) := (dl / 65536) mod 256;      pkt (plen + 9) := (dl / 256) mod 256;
            pkt (plen + 10) := dl mod 256;
            plen := plen + 11;
            pkt (plen) := crc (pkt, 0, plen - 1);
            plen := plen + 1;
        end procedure;

        procedure appendData (b : integer) is
        begin
            pkt (plen) := b mod 256; plen := plen + 1;
        end procedure;

        procedure appendDataCRC (first : integer; corrupt : boolean := false) is
            variable c : integer;
        begin
            c := crc (pkt, first, plen - 1);
            if corrupt then c := (c + 1) mod 256; end if;
            pkt (plen) := c; plen := plen + 1;
        end procedure;

        -- write the packet into the initiator transmit FIFO, EOP at the end
        procedure send is
        begin
            for i in 0 to plen loop
                wait until rising_edge (iClock);
                while iTxFull = '1' loop
                    iTxWrite <= '0';
                    wait until rising_edge (iClock);
                end loop;
                iTxWrite <= '1';
                if i = plen then
                    iTxData <= '1' & x"00";     -- EOP
                else
                    iTxData <= '0' & std_logic_vector (to_unsigned (pkt (i), 8));
                end if;
            end loop;
            wait until rising_edge (iClock);
            iTxWrite <= '0';
            nCmd := nCmd + 1;
        end procedure;

        -- read one packet from the initiator receive FIFO (term: 0 EOP, 1 EEP, -1 timeout)
        procedure receive (timeout : time := 2 ms) is
            variable t0 : time;
        begin
            rlen := 0; term := -1;
            t0 := now;
            loop
                wait until rising_edge (iClock);
                if iRxEmpty = '0' then
                    iRxRead <= '1';
                    wait until rising_edge (iClock);
                    iRxRead <= '0';
                    wait until rising_edge (iClock);  -- data valid one clock after readEnable
                    if iRxData (8) = '1' then
                        term := to_integer (unsigned (iRxData (7 downto 0)));
                        exit;
                    end if;
                    rx (rlen) := to_integer (unsigned (iRxData (7 downto 0)));
                    rlen := rlen + 1;
                end if;
                exit when now - t0 > timeout;
            end loop;
            if term >= 0 then nRep := nRep + 1; end if;
        end procedure;

        -- expected reply header; rap = reply address bytes after leading-zero strip
        procedure expHeader (cmd, ral, status : integer; rap : byteBuf; nrap : integer; isRead : boolean; dl : integer) is
            variable h : integer;
        begin
            elen := 0;
            for i in 0 to nrap - 1 loop
                exp (elen) := rap (i); elen := elen + 1;
            end loop;
            h := elen;
            exp (elen) := cILA; exp (elen + 1) := 1; exp (elen + 2) := cmd * 4 + ral;
            exp (elen + 3) := status; exp (elen + 4) := cTLA;
            exp (elen + 5) := tid / 256; exp (elen + 6) := tid mod 256;
            elen := elen + 7;
            if isRead then
                exp (elen) := 0;
                exp (elen + 1) := (dl / 65536) mod 256; exp (elen + 2) := (dl / 256) mod 256;
                exp (elen + 3) := dl mod 256;
                elen := elen + 4;
            end if;
            exp (elen) := crc (exp, h, elen - 1);
            elen := elen + 1;
        end procedure;

        procedure checkReply (name : string) is
            variable good : boolean := true;
            variable d    : line;
        begin
            receive;
            if term /= 0 or rlen /= elen then
                good := false;
            else
                for i in 0 to elen - 1 loop
                    if rx (i) /= exp (i) then good := false; end if;
                end loop;
            end if;
            if not good then
                write (d, string'("term=") & integer'image (term) & " len=" & integer'image (rlen) &
                       " exp len=" & integer'image (elen) & " got:");
                for i in 0 to minimum (rlen, 20) - 1 loop
                    write (d, " " & hex2 (rx (i)));
                end loop;
                write (d, string'(" exp:"));
                for i in 0 to minimum (elen, 20) - 1 loop
                    write (d, " " & hex2 (exp (i)));
                end loop;
                result (name, false, d.all);
            else
                result (name, true);
            end if;
        end procedure;

        procedure checkMemory (name : string; first, last : integer) is
            variable good : boolean := true;
            variable bad  : integer := -1;
        begin
            -- the bus access may still be running (a command without a reply is
            -- still on the link): poll for up to 50 us
            for t in 1 to 50 loop
                good := true;
                for i in first to last loop
                    if memory (i) /= shadow (i) then good := false; end if;
                end loop;
                exit when good;
                wait for 1 us;
            end loop;
            good := true;
            for i in first to last loop
                if memory (i) /= shadow (i) then
                    good := false;
                    if bad < 0 then bad := i; end if;
                end if;
            end loop;
            if good then
                result (name, true);
            else
                result (name, false, "first mismatch at 0x" & hex2 (bad / 256) & hex2 (bad mod 256));
            end if;
        end procedure;

        procedure doWrite (name : string; cmd, addr, n : integer; corrupt : boolean := false) is
            variable ds     : integer;
            variable noRA   : byteBuf;
            variable status : integer := 0;
        begin
            header (cmd, 0, noRA, addr, n);
            ds := plen;
            for i in 0 to n - 1 loop
                appendData ((addr + i) * 13 + tid);
            end loop;
            appendDataCRC (ds, corrupt);
            send;
            if corrupt then
                status := 4;
            end if;
            if not corrupt or (cmd mod 8) < 4 then          -- verify bit clear: data is written
                for i in 0 to n - 1 loop
                    shadow (addr + i) := std_logic_vector (to_unsigned (pkt (ds + i), 8));
                end loop;
            end if;
            if (cmd / 2) mod 2 = 1 then                     -- reply bit
                expHeader (cmd, 0, status, noRA, 0, false, 0);
                checkReply (name & ": reply");
            end if;
            checkMemory (name & ": memory", addr, addr + n - 1);
        end procedure;

        procedure doRead (name : string; addr, n : integer) is
            variable noRA : byteBuf;
        begin
            header (2#0011#, 0, noRA, addr, n);
            send;
            expHeader (2#0011#, 0, 0, noRA, 0, true, n);
            for i in 0 to n - 1 loop
                exp (elen) := to_integer (unsigned (shadow (addr + i))); elen := elen + 1;
            end loop;
            exp (elen) := crc (exp, elen - n, elen - 1); elen := elen + 1;
            checkReply (name);
        end procedure;

    begin
        wait until reset = '0';

        ------------------------------------------------------------------
        -- Link start
        ------------------------------------------------------------------
        wait until (tLinkStatus (4) = '1' and iLinkStatus (4) = '1') for 500 us;
        result ("Link reaches Run state on both nodes", tLinkStatus (4) = '1' and iLinkStatus (4) = '1');
        wait for 5 us;

        ------------------------------------------------------------------
        -- Basic transactions over the link
        ------------------------------------------------------------------
        doWrite ("Write incrementing, verify, reply, 16 B", 2#1111#, 16#0100#, 16);
        doWrite ("Write incrementing, no verify, reply, 32 B", 2#1011#, 16#0200#, 32);
        doWrite ("Write incrementing, no reply, 8 B", 2#1001#, 16#0300#, 8);
        doRead  ("Read incrementing, 64 B", 16#0100#, 64);
        doRead  ("Read incrementing, 4 B", 16#0300#, 4);

        ------------------------------------------------------------------
        -- Read-modify-write, 4 bytes (Data Length 8): reply carries the old
        -- data; memory = (data and mask) or (old and not mask)
        ------------------------------------------------------------------
        rmw : for dummy in 1 to 1 loop
            header (2#0111#, 0, exp, 16#0400#, 8);
            v := plen;
            for i in 0 to 3 loop appendData (16#A5# + i * 16#11#); end loop;
            appendData (16#F0#); appendData (16#0F#); appendData (16#FF#); appendData (16#00#);
            appendDataCRC (v);
            send;
            elen := 0;
            expHeader (2#0111#, 0, 0, exp, 0, true, 4);
            for i in 0 to 3 loop
                exp (elen) := to_integer (unsigned (shadow (16#0400# + i))); elen := elen + 1;
            end loop;
            exp (elen) := crc (exp, elen - 4, elen - 1); elen := elen + 1;
            for i in 0 to 3 loop
                shadow (16#0400# + i) := std_logic_vector (
                    (to_unsigned (pkt (v + i), 8) and to_unsigned (pkt (v + 4 + i), 8)) or
                    (unsigned (shadow (16#0400# + i)) and not to_unsigned (pkt (v + 4 + i), 8)));
            end loop;
            checkReply ("RMW 4 B: reply with the old data");
            checkMemory ("RMW 4 B: memory", 16#0400#, 16#0403#);
        end loop;

        ------------------------------------------------------------------
        -- Data CRC errors
        ------------------------------------------------------------------
        doWrite ("Verified write, data CRC error", 2#1111#, 16#0500#, 16, corrupt => true);
        doWrite ("Unverified write, data CRC error", 2#1011#, 16#0600#, 16, corrupt => true);

        ------------------------------------------------------------------
        -- Reply address (8 bytes, leading zeros stripped)
        ------------------------------------------------------------------
        ra_test : for dummy in 1 to 1 loop
            for i in 0 to 7 loop rx (i) := 0; end loop;
            rx (5) := 16#03#; rx (6) := 16#00#; rx (7) := 16#07#;
            header (2#0011#, 2, rx, 16#0100#, 8);
            send;
            rx (0) := 16#03#; rx (1) := 16#00#; rx (2) := 16#07#;   -- expected reply address prefix
            expHeader (2#0011#, 2, 0, rx, 3, true, 8);
            for i in 0 to 7 loop
                exp (elen) := to_integer (unsigned (shadow (16#0100# + i))); elen := elen + 1;
            end loop;
            exp (elen) := crc (exp, elen - 8, elen - 1); elen := elen + 1;
            checkReply ("Read with reply address 00 00 00 00 00 03 00 07");
        end loop;

        ------------------------------------------------------------------
        -- 1 KiB write and read back: several times the CODEC FIFO depth,
        -- so link flow control (FCT / credit) is exercised in both directions
        ------------------------------------------------------------------
        doWrite ("Write 1024 B, verify off, reply", 2#1011#, 16#1000#, 1024);
        doRead  ("Read 1024 B", 16#1000#, 1024);
        doWrite ("Write 2048 B, verify on, reply", 2#1111#, 16#2000#, 2048);
        doRead  ("Read 2048 B", 16#2000#, 2048);

        ------------------------------------------------------------------
        -- Time-code from the initiator arrives on the RMAPTargetIP outputs.
        -- The CODEC asserts tickOut only for a time value one more than the
        -- previous one (ECSS-E-ST-50-12C 8.12), so send 44 and then 45.
        ------------------------------------------------------------------
        wait until rising_edge (iClock);
        iTimeIn <= "101100"; iFlagsIn <= "01"; iTickIn <= '1';
        wait until rising_edge (iClock);
        iTickIn <= '0';
        wait for 5 us;
        wait until rising_edge (iClock);
        iTimeIn <= "101101"; iFlagsIn <= "10"; iTickIn <= '1';
        wait until rising_edge (iClock);
        iTickIn <= '0';
        wait for 5 us;
        result ("Time-code passed to tickOut/timeOut/controlFlagsOut",
                tickCount = 1 and lastTime = "101101" and lastFlags = "10",
                "ticks=" & integer'image (tickCount));

        ------------------------------------------------------------------
        -- Statistics (vector MSB downto LSB: LinkDown, LinkUp, RxByte, TxByte,
        -- RxEEP, TxEEP, RxEOP, TxEOP)
        ------------------------------------------------------------------
        wait for 5 us;
        v := to_integer (unsigned (statisticalInformation (63 downto 32)));
        result ("statisticalInformation ReceiveEOPCount = commands sent", v = nCmd,
                "got " & integer'image (v) & ", expected " & integer'image (nCmd));
        v := to_integer (unsigned (statisticalInformation (31 downto 0)));
        result ("statisticalInformation TransmitEOPCount = replies received", v = nRep,
                "got " & integer'image (v) & ", expected " & integer'image (nRep));
        v := to_integer (unsigned (statisticalInformation (223 downto 192)));
        result ("statisticalInformation LinkUpCount = 1", v = 1, "got " & integer'image (v));
        v := to_integer (unsigned (statisticalInformation (255 downto 224)));
        result ("statisticalInformation LinkDownCount = 0", v = 0, "got " & integer'image (v));

        ------------------------------------------------------------------
        write (L, string'("==== tb_RMAPTargetIP_CODEC, bus width ") & integer'image (gBusWidth) &
               ": " & integer'image (nPass) & " passed, " & integer'image (nFail) & " failed ====");
        writeline (output, L);
        done <= true;
        wait;
    end process;

end sim;
