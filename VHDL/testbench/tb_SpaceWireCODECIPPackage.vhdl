-------------------------------------------------------------------------------
-- Simulation-only stand-in for SpaceWireCODECIPPackage (normally part of the
-- external SpaceWire CODEC IP). Only the type used by RMAPTargetIP is defined.
-- Do not add this file to a synthesis project that uses the real CODEC.
-------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.all;

package SpaceWireCODECIPPackage is
    type bit32X8Array is array (0 to 7) of std_logic_vector (31 downto 0);
end SpaceWireCODECIPPackage;
