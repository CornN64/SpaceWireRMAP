------------------------------------------------------------------------------
-- The MIT License (MIT)
--
-- Copyright (c) <2013> <Shimafuji Electric Inc., Osaka University, JAXA>
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in
-- all copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
-- THE SOFTWARE.
-------------------------------------------------------------------------------
-- Vendor-independent 8-bit x 2048-word synchronous FIFO.
--
-- Drop-in replacement for the former Xilinx (fifo_generator) and Altera
-- (scfifo) cores. Behaviour matches the original core configuration:
--   * single clock, standard (non first-word-fall-through) read mode:
--     dataOut is updated on the clock edge after readEnable = '1'
--   * asynchronous, active-high reset (clears the FIFO, not the memory)
--   * writes while full and reads while empty are ignored
--   * empty / full / dataCount update on the clock edge after an operation
--   * dataCount is 11 bits wide and, as in the vendor cores, reads 0 when
--     the FIFO holds 2048 words (use 'full' to tell full from empty)
--
-- Written in plain VHDL-93 so that synthesis tools infer a block RAM
-- (Xilinx, Intel/Altera, Microchip/Microsemi, Lattice, ...).
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;

entity RMAPTargetIPBufferFIFO8x2k is
    generic (
        gDataWidth    : positive := 8;
        gAddressWidth : positive := 11   -- depth = 2**gAddressWidth
        );
    port (
        clock       : in  std_logic;
        reset       : in  std_logic;
        writeEnable : in  std_logic;
        dataIn      : in  std_logic_vector (gDataWidth - 1 downto 0);
        readEnable  : in  std_logic;
        dataOut     : out std_logic_vector (gDataWidth - 1 downto 0);
        empty       : out std_logic;
        full        : out std_logic;
        dataCount   : out std_logic_vector (gAddressWidth - 1 downto 0)
        );
end RMAPTargetIPBufferFIFO8x2k;

architecture rtl of RMAPTargetIPBufferFIFO8x2k is

    constant cDepth : positive := 2 ** gAddressWidth;

    type memoryArray is array (0 to cDepth - 1) of std_logic_vector (gDataWidth - 1 downto 0);
    signal memory : memoryArray;

    signal writePointer : unsigned (gAddressWidth - 1 downto 0);
    signal readPointer  : unsigned (gAddressWidth - 1 downto 0);
    signal count        : unsigned (gAddressWidth downto 0);  -- 0 .. cDepth
    signal iEmpty       : std_logic;
    signal iFull        : std_logic;
    signal doWrite      : std_logic;
    signal doRead       : std_logic;

begin

    iEmpty  <= '1' when count = 0      else '0';
    iFull   <= '1' when count = cDepth else '0';
    doWrite <= writeEnable and not iFull;
    doRead  <= readEnable and not iEmpty;

    empty     <= iEmpty;
    full      <= iFull;
    dataCount <= std_logic_vector (count (gAddressWidth - 1 downto 0));

    ----------------------------------------------------------------------
    -- Storage: no reset, synchronous write and registered read so that
    -- the array maps onto a simple dual-port block RAM.
    ----------------------------------------------------------------------
    memoryWrite : process (clock)
    begin
        if (clock'event and clock = '1') then
            if (doWrite = '1') then
                memory (to_integer (writePointer)) <= dataIn;
            end if;
        end if;
    end process;

    memoryRead : process (clock)
    begin
        if (clock'event and clock = '1') then
            if (doRead = '1') then
                dataOut <= memory (to_integer (readPointer));
            end if;
        end if;
    end process;

    ----------------------------------------------------------------------
    -- Pointers and occupancy.
    ----------------------------------------------------------------------
    control : process (clock, reset)
    begin
        if (reset = '1') then
            writePointer <= (others => '0');
            readPointer  <= (others => '0');
            count        <= (others => '0');
        elsif (clock'event and clock = '1') then
            if (doWrite = '1') then
                writePointer <= writePointer + 1;
            end if;
            if (doRead = '1') then
                readPointer <= readPointer + 1;
            end if;
            if (doWrite = '1' and doRead = '0') then
                count <= count + 1;
            elsif (doWrite = '0' and doRead = '1') then
                count <= count - 1;
            end if;
        end if;
    end process;

end rtl;
